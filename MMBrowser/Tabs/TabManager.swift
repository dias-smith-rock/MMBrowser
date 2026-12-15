import Foundation
import UIKit
import WebKit

protocol TabManagerDelegate: AnyObject {
    func tabManagerDidUpdate(_ manager: TabManager)
    func tabManager(_ manager: TabManager, didSelect tab: BrowserTab)
}

final class TabManager {
    weak var delegate: TabManagerDelegate?

    private(set) var tabs: [BrowserTab] = []
    private(set) var selectedIndex: Int = 0
    private(set) var containers: [BrowserContainer] = []
    /// Last focused normal-tab container; restored across launches even when tabs are closed on exit.
    private(set) var lastActiveContainerID: UUID?
    /// Previous account before the last switch — used for chip long-press quick switch.
    private(set) var previousContainerID: UUID?

    private let sessionKey = "mmbrowser.tabs.session"
    private static let sessionFileName = "mmbrowser.session.json"
    private var persistSessionWorkItem: DispatchWorkItem?
    private let containersKey = "mmbrowser.containers"
    private let lastContainerKey = "mmbrowser.containers.lastActive"
    /// Marks migration from Default/Work/Personal → FB-1… then → Personal/Work/Social.
    private let containersPresetKey = "mmbrowser.containers.preset.v2"
    private let containersPresetV3Key = "mmbrowser.containers.preset.v3"
    /// Set when tabs were intentionally closed on exit; cleared on next launch.
    private let cleanExitKey = "mmbrowser.tabs.cleanExit"
    private let defaults = UserDefaults.standard

    var selectedTab: BrowserTab? {
        guard tabs.indices.contains(selectedIndex) else { return nil }
        return tabs[selectedIndex]
    }

    var normalTabs: [BrowserTab] { tabs.filter { !$0.isIncognito } }
    var incognitoTabs: [BrowserTab] { tabs.filter { $0.isIncognito } }

    var sortedContainers: [BrowserContainer] {
        containers.sorted { $0.sortIndex < $1.sortIndex }
    }

    /// Spaces visible in the current App Lock session (hides locked spaces in decoy mode).
    var visibleContainers: [BrowserContainer] {
        let all = sortedContainers
        guard AppLockCoordinator.shared.hidesProtectedContent else { return all }
        return all.filter { !SpaceLockStore.isConfigured($0.id) }
    }

    /// Whether lock-feature entry points (e.g. Lock Space) should be shown.
    var showsLockFeatureEntries: Bool {
        !AppLockCoordinator.shared.hidesProtectedContent
    }

    var defaultContainer: BrowserContainer {
        sortedContainers.first ?? containers[0]
    }

    /// Prefer last active container when it still exists; otherwise Default.
    var resolvedLastActiveContainerID: UUID {
        if let id = lastActiveContainerID, container(id: id) != nil { return id }
        return defaultContainer.id
    }

    /// Switch browsing identity: select most-recent tab in the account, or open a new tab.
    @discardableResult
    func switchToAccount(_ id: UUID) -> BrowserTab? {
        guard container(id: id) != nil else { return nil }
        if let current = lastActiveContainerID ?? selectedTab.flatMap({ $0.isIncognito ? nil : $0.containerID }),
           current != id {
            previousContainerID = current
        }
        lastActiveContainerID = id
        defaults.set(id.uuidString, forKey: lastContainerKey)

        let candidates = normalTabs
            .filter { $0.containerID == id }
            .sorted { $0.lastAccessed > $1.lastAccessed }
        if let best = candidates.first {
            selectTab(id: best.id)
            return best
        }
        return addTab(incognito: false, select: true, containerID: id)
    }

    /// Home swipe: keep the current New Tab page selected, only change its Space.
    @discardableResult
    func adoptContainerOnCurrentNewTab(_ id: UUID) -> Bool {
        guard container(id: id) != nil else { return false }
        guard let tab = selectedTab, tab.isNewTabPage, !tab.isIncognito else { return false }
        let current = lastActiveContainerID ?? tab.containerID
        if current != id {
            previousContainerID = current
        }
        lastActiveContainerID = id
        defaults.set(id.uuidString, forKey: lastContainerKey)
        tab.containerID = id
        notifyUpdated()
        return true
    }

    /// Account to jump to from a chip long-press (previous, else another space).
    func quickSwitchTargetAccountID() -> UUID? {
        if let previous = previousContainerID, container(id: previous) != nil,
           previous != resolvedLastActiveContainerID {
            return previous
        }
        return sortedContainers.first(where: { $0.id != resolvedLastActiveContainerID })?.id
    }

    func uniqueAccountName(base: String) -> String {
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let root = trimmed.isEmpty ? "Space" : trimmed
        if !containers.contains(where: { $0.name.caseInsensitiveCompare(root) == .orderedSame }) {
            return root
        }
        var index = 2
        while containers.contains(where: { $0.name.caseInsensitiveCompare("\(root) \(index)") == .orderedSame }) {
            index += 1
        }
        return "\(root) \(index)"
    }

    /// Clone a Space’s settings into a new identity (new `sessionID` so logins stay separate).
    @discardableResult
    func duplicateContainer(id: UUID) -> BrowserContainer? {
        guard let source = container(id: id) else { return nil }
        let name = uniqueAccountName(base: source.name)
        let colorIndex = containers.count % AccountColor.palette.count
        let draft = BrowserContainer(
            id: UUID(),
            name: name,
            sessionID: UUID(),
            sortIndex: 0,
            colorIndex: colorIndex,
            customColorHex: source.customColorHex,
            locationMode: source.locationMode,
            latitude: source.latitude,
            longitude: source.longitude,
            timeZoneIdentifier: source.timeZoneIdentifier,
            locationPresetID: source.locationPresetID,
            pinnedSites: source.pinnedSites,
            persistence: source.persistence,
            identity: source.identity,
            templateID: source.templateID
        )
        return addContainer(draft)
    }

    func accountColor(for tab: BrowserTab) -> UIColor {
        if let c = container(id: tab.containerID) {
            return AccountColor.color(for: c)
        }
        return AccountColor.color(at: 0)
    }

    func accountColor(forContainer id: UUID) -> UIColor {
        if let c = container(id: id) {
            return AccountColor.color(for: c)
        }
        return AccountColor.color(at: 0)
    }

    init() {
        loadPersistedContainers()
        LibraryMigration.runIfNeeded(containers: &containers)
        persistContainers()
        let cleanExit = defaults.bool(forKey: cleanExitKey)
        defaults.set(false, forKey: cleanExitKey)

        // Only skip restore after an intentional "close tabs on exit" cleanup.
        // Abnormal termination keeps the last persisted session for crash recovery.
        if cleanExit {
            clearPersistedSession()
            tabs = [BrowserTab(containerID: resolvedLastActiveContainerID)]
            selectedIndex = 0
            noteActiveContainer(from: selectedTab)
            return
        }

        if restorePersistedSession() {
            noteActiveContainer(from: selectedTab)
            return
        }

        tabs = [BrowserTab(containerID: resolvedLastActiveContainerID)]
        selectedIndex = 0
        noteActiveContainer(from: selectedTab)
    }

    func container(id: UUID) -> BrowserContainer? {
        containers.first { $0.id == id }
    }

    func containerName(for tab: BrowserTab) -> String {
        container(id: tab.containerID)?.name ?? defaultContainer.name
    }

    func sessionID(for tab: BrowserTab) -> UUID {
        container(id: tab.containerID)?.sessionID ?? defaultContainer.sessionID
    }

    func mostRecentTab(inContainer id: UUID) -> BrowserTab? {
        tabs
            .filter { !$0.isIncognito && $0.containerID == id }
            .max(by: { $0.lastAccessed < $1.lastAccessed })
    }

    func userAgentSettings(forContainer id: UUID) -> TabUserAgentSettings {
        if let tab = mostRecentTab(inContainer: id) {
            return tab.userAgentSettings
        }
        let container = container(id: id) ?? defaultContainer
        return .defaultForNewTab(in: container)
    }

    /// - Parameter containerID: Container for a normal tab. Defaults to the selected tab's container, or Default.
    /// - Parameter inheritUserAgentFrom: Copy UA from this tab (e.g. link-open). Omit for toolbar + defaults.
    @discardableResult
    func addTab(
        incognito: Bool = false,
        select: Bool = true,
        containerID: UUID? = nil,
        inheritUserAgentFrom sourceTab: BrowserTab? = nil
    ) -> BrowserTab {
        let resolvedContainerID: UUID = {
            if let containerID, container(id: containerID) != nil { return containerID }
            if let selected = selectedTab, !selected.isIncognito {
                return selected.containerID
            }
            return defaultContainer.id
        }()
        let tab = BrowserTab(isIncognito: incognito, containerID: resolvedContainerID)
        if let sourceTab {
            tab.applyUserAgentSettings(sourceTab.userAgentSettings)
        } else if incognito {
            tab.applyUserAgentSettings(.incognitoToolbarDefault)
        } else {
            let container = container(id: resolvedContainerID) ?? defaultContainer
            tab.applyUserAgentSettings(.defaultForNewTab(in: container))
        }
        tabs.append(tab)
        if select {
            selectedIndex = tabs.count - 1
            tab.lastAccessed = Date()
            noteActiveContainer(from: tab)
            delegate?.tabManager(self, didSelect: tab)
        }
        notifyUpdated()
        AppAnalytics.logTabOpen(
            source: incognito ? "new_incognito" : "new_tab",
            incognito: incognito,
            tabCount: tabs.count
        )
        return tab
    }

    func selectTab(id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        selectedIndex = index
        tabs[index].lastAccessed = Date()
        noteActiveContainer(from: tabs[index])
        delegate?.tabManager(self, didSelect: tabs[index])
        notifyUpdated()
    }

    /// Indices of tabs that address-bar swipe may move between (same pool + same container for normal tabs).
    /// New Tab / Space Hub pages stay out of the queue — swipe only cycles real pages.
    private func swipePoolIndices(around tab: BrowserTab) -> [Int] {
        tabs.indices.filter { index in
            let candidate = tabs[index]
            guard candidate.isIncognito == tab.isIncognito else { return false }
            // Never include New Tab placeholders in address-bar swipe (to or from).
            if candidate.isNewTabPage { return false }
            if tab.isIncognito { return true }
            return candidate.containerID == tab.containerID
        }
    }

    func tabIndex(adjacentOffset offset: Int) -> Int? {
        guard let current = selectedTab else { return nil }
        let pool = swipePoolIndices(around: current)
        guard let pos = pool.firstIndex(of: selectedIndex) else { return nil }
        let next = pos + offset
        guard pool.indices.contains(next) else { return nil }
        return pool[next]
    }

    func canSelectAdjacentTab(offset: Int) -> Bool {
        tabIndex(adjacentOffset: offset) != nil
    }

    func tab(adjacentOffset offset: Int) -> BrowserTab? {
        guard let index = tabIndex(adjacentOffset: offset) else { return nil }
        return tabs[index]
    }

    @discardableResult
    func selectAdjacentTab(offset: Int) -> Bool {
        guard let newIndex = tabIndex(adjacentOffset: offset), newIndex != selectedIndex else { return false }
        selectedIndex = newIndex
        tabs[newIndex].lastAccessed = Date()
        noteActiveContainer(from: tabs[newIndex])
        delegate?.tabManager(self, didSelect: tabs[newIndex])
        notifyUpdated()
        return true
    }

    func recentBrowsedTabs(limit: Int = 1) -> [BrowserTab] {
        tabs
            .filter { !$0.isIncognito && !$0.isNewTabPage && $0.url != nil }
            .sorted { $0.lastAccessed > $1.lastAccessed }
            .prefix(limit)
            .map { $0 }
    }

    func closeAllIncognitoTabs() {
        let privateTabs = incognitoTabs
        guard !privateTabs.isEmpty else { return }
        for tab in privateTabs {
            tab.clearNavigationHistory()
            tab.webController?.cleanup()
            tab.webController = nil
            tab.snapshot = nil
            TabSnapshotStore.remove(for: tab.id)
        }
        tabs.removeAll { $0.isIncognito }
        if tabs.isEmpty {
            let replacement = BrowserTab(containerID: resolvedLastActiveContainerID)
            tabs = [replacement]
            selectedIndex = 0
            noteActiveContainer(from: replacement)
            delegate?.tabManager(self, didSelect: replacement)
        } else {
            selectedIndex = min(selectedIndex, tabs.count - 1)
            if let selected = selectedTab {
                selected.lastAccessed = Date()
                noteActiveContainer(from: selected)
                delegate?.tabManager(self, didSelect: selected)
            }
        }
        notifyUpdated()
    }

    func closeTab(id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        let closing = tabs[index]
        let wasIncognito = closing.isIncognito
        let previouslySelectedID = selectedTab?.id
        let closingWasSelected = previouslySelectedID == id
        AppAnalytics.logTabClose(
            source: "single",
            incognito: wasIncognito,
            tabCount: max(tabs.count - 1, 0)
        )
        closing.clearNavigationHistory()
        closing.webController?.cleanup()
        closing.webController = nil
        closing.snapshot = nil
        TabSnapshotStore.remove(for: closing.id)
        tabs.remove(at: index)

        if tabs.isEmpty {
            let replacement = BrowserTab(containerID: resolvedLastActiveContainerID)
            tabs = [replacement]
            selectedIndex = 0
            noteActiveContainer(from: replacement)
            delegate?.tabManager(self, didSelect: replacement)
        } else if closingWasSelected {
            // Closing the selected tab: pick the neighbor that slid into its place.
            selectedIndex = min(index, tabs.count - 1)
            if let selected = selectedTab {
                selected.lastAccessed = Date()
                noteActiveContainer(from: selected)
                delegate?.tabManager(self, didSelect: selected)
            }
        } else if let previouslySelectedID,
                  let keepIndex = tabs.firstIndex(where: { $0.id == previouslySelectedID }) {
            // Closing a background tab must not steal selection.
            selectedIndex = keepIndex
        } else {
            selectedIndex = min(selectedIndex, tabs.count - 1)
        }

        if wasIncognito, incognitoTabs.isEmpty {
            for tab in tabs where tab.isIncognito {
                tab.webController?.cleanup()
                tab.webController = nil
                tab.snapshot = nil
            }
        }
        notifyUpdated()
    }

    func closeAllTabsAndReset() {
        for tab in tabs {
            tab.clearNavigationHistory()
            tab.webController?.cleanup()
            tab.webController = nil
            tab.snapshot = nil
            TabSnapshotStore.remove(for: tab.id)
        }
        let fresh = BrowserTab(containerID: resolvedLastActiveContainerID)
        tabs = [fresh]
        selectedIndex = 0
        noteActiveContainer(from: fresh)
        markCleanExitAndClearSession()
        delegate?.tabManager(self, didSelect: fresh)
        notifyUpdated()
    }

    func clearAllSnapshots() {
        for tab in tabs {
            tab.snapshot = nil
            TabSnapshotStore.remove(for: tab.id)
        }
        delegate?.tabManagerDidUpdate(self)
    }

    func tabs(matching query: String, incognito: Bool) -> [BrowserTab] {
        let base = incognito ? incognitoTabs : normalTabs
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return base }
        return base.filter {
            let name = containerName(for: $0)
            return $0.title.lowercased().contains(q)
                || ($0.url?.absoluteString.lowercased().contains(q) ?? false)
                || name.lowercased().contains(q)
        }
    }

    // MARK: - Containers

    @discardableResult
    func addContainer(_ draft: BrowserContainer) -> BrowserContainer? {
        let trimmed = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard PremiumStore.canCreateSpaceSync(currentCount: containers.count) else { return nil }
        if containers.contains(where: { $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return nil
        }
        let nextIndex = (containers.map(\.sortIndex).max() ?? -1) + 1
        let container = BrowserContainer(
            id: draft.id,
            name: trimmed,
            sessionID: draft.sessionID,
            sortIndex: nextIndex,
            colorIndex: draft.colorIndex >= 0 ? draft.colorIndex : nextIndex,
            customColorHex: draft.customColorHex,
            locationMode: draft.locationMode,
            latitude: draft.latitude,
            longitude: draft.longitude,
            timeZoneIdentifier: draft.timeZoneIdentifier,
            locationPresetID: draft.locationPresetID,
            pinnedSites: draft.pinnedSites,
            persistence: draft.persistence,
            identity: draft.identity,
            templateID: draft.templateID
        )
        containers.append(container)
        notifyUpdated()
        AppAnalytics.logSpaceCreate(spaceCount: containers.count, source: "tab_manager")
        return container
    }

    @discardableResult
    func addContainer(name: String) -> BrowserContainer? {
        let preset = SpoofLocationPreset.all[containers.count % SpoofLocationPreset.all.count]
        return addContainer(
            BrowserContainer(
                id: UUID(),
                name: name,
                sessionID: UUID(),
                sortIndex: 0,
                location: preset
            )
        )
    }

    @discardableResult
    func renameContainer(id: UUID, to name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let index = containers.firstIndex(where: { $0.id == id }) else { return false }
        if containers.contains(where: { $0.id != id && $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return false
        }
        containers[index].name = trimmed
        notifyUpdated()
        return true
    }

    /// Updates name and location settings. Rebuilds WebViews in that container when location changes.
    @discardableResult
    func updateContainer(_ updated: BrowserContainer) -> Bool {
        let trimmed = updated.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let index = containers.firstIndex(where: { $0.id == updated.id }) else { return false }
        if containers.contains(where: { $0.id != updated.id && $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return false
        }
        let previous = containers[index]
        let next = BrowserContainer(
            id: previous.id,
            name: trimmed,
            sessionID: previous.sessionID,
            sortIndex: previous.sortIndex,
            colorIndex: updated.colorIndex,
            customColorHex: updated.customColorHex,
            locationMode: updated.locationMode,
            latitude: updated.latitude,
            longitude: updated.longitude,
            timeZoneIdentifier: updated.timeZoneIdentifier,
            locationPresetID: updated.locationPresetID,
            pinnedSites: updated.pinnedSites,
            persistence: updated.persistence,
            identity: updated.identity,
            templateID: updated.templateID
        )
        containers[index] = next
        let locationChanged =
            previous.locationMode != next.locationMode
            || abs(previous.latitude - next.latitude) > 0.0000001
            || abs(previous.longitude - next.longitude) > 0.0000001
            || previous.timeZoneIdentifier != next.timeZoneIdentifier
        let identityChanged = previous.identity != next.identity
        notifyUpdated()
        if locationChanged || identityChanged {
            invalidateWebViews(inContainer: previous.id)
        }
        return true
    }

    func invalidateWebViews(inContainer containerID: UUID) {
        var touched = false
        for tab in tabs where !tab.isIncognito && tab.containerID == containerID {
            tab.webController?.cleanup()
            tab.webController = nil
            touched = true
        }
        guard touched else { return }
        delegate?.tabManagerDidUpdate(self)
        if let selected = selectedTab {
            delegate?.tabManager(self, didSelect: selected)
        }
    }

    func reorderContainers(ids: [UUID]) {
        guard Set(ids) == Set(containers.map(\.id)), ids.count == containers.count else { return }
        var byID = Dictionary(uniqueKeysWithValues: containers.map { ($0.id, $0) })
        var reordered: [BrowserContainer] = []
        for (offset, id) in ids.enumerated() {
            guard var item = byID[id] else { continue }
            item.sortIndex = offset
            reordered.append(item)
        }
        containers = reordered
        notifyUpdated()
    }

    /// Moves tabs into the default container, then removes the container and its session store.
    @discardableResult
    func deleteContainer(id: UUID) -> Bool {
        guard containers.count > 1,
              let index = containers.firstIndex(where: { $0.id == id }) else { return false }
        let removed = containers[index]
        let fallback = containers.first(where: { $0.id != id }) ?? defaultContainer
        for tab in tabs where !tab.isIncognito && tab.containerID == id {
            let oldSession = sessionID(for: tab)
            tab.containerID = fallback.id
            if oldSession != fallback.sessionID {
                tab.webController?.cleanup()
                tab.webController = nil
                tab.clearSessionAvatar()
            }
        }
        containers.remove(at: index)
        reindexContainers()
        if lastActiveContainerID == id {
            lastActiveContainerID = fallback.id
        }
        TabSessionStore.removeIfOrphaned(sessionID: removed.sessionID, containers: containers)
        purgeContainerLibraryData(containerID: removed.id)
        SpaceLockStore.removeLock(for: removed.id)
        notifyUpdated()
        return true
    }

    private func purgeContainerLibraryData(containerID: UUID) {
        HistoryStore.shared.clear(containerID: containerID)
        PlaybackHistoryStore.shared.clear(containerID: containerID)
        MySongsStore.shared.clear(containerID: containerID)
        BookmarkStore.shared.clear(containerID: containerID)
        NavigationStore.shared.remove(containerID: containerID)
        WatchLaterStore.shared.clear(containerID: containerID)
        ReadingListStore.shared.clear(containerID: containerID)
        PasswordStore.shared.clear(containerID: containerID)
    }

    func moveTab(_ id: UUID, toContainer containerID: UUID) {
        guard let tab = tabs.first(where: { $0.id == id }),
              let destination = container(id: containerID),
              tab.containerID != containerID else { return }
        let oldSession = sessionID(for: tab)
        tab.containerID = destination.id
        if oldSession != destination.sessionID {
            tab.webController?.cleanup()
            tab.webController = nil
            tab.clearSessionAvatar()
        }
        if selectedTab?.id == id {
            noteActiveContainer(from: tab)
        }
        notifyUpdated()
    }

    /// Compatibility wrapper used by older call sites that still pass a container name.
    func moveTab(_ id: UUID, toGroup name: String) {
        if let match = containers.first(where: { $0.name == name }) {
            moveTab(id, toContainer: match.id)
            return
        }
        if let created = addContainer(name: name) {
            moveTab(id, toContainer: created.id)
        }
    }

    private func reindexContainers() {
        let sorted = sortedContainers
        containers = sorted.enumerated().map { offset, item in
            var copy = item
            copy.sortIndex = offset
            return copy
        }
    }

    func reorderTab(id: UUID, toDisplayIndex dest: Int, incognito: Bool) {
        let poolIndices = tabs.indices.filter { tabs[$0].isIncognito == incognito }
        guard let fromPool = poolIndices.firstIndex(where: { tabs[$0].id == id }),
              poolIndices.indices.contains(dest),
              fromPool != dest else { return }

        var pool = poolIndices.map { tabs[$0] }
        let item = pool.remove(at: fromPool)
        pool.insert(item, at: dest)

        let selectedID = selectedTab?.id
        var merged: [BrowserTab] = []
        merged.reserveCapacity(tabs.count)
        var poolCursor = 0
        for tab in tabs {
            if tab.isIncognito == incognito {
                merged.append(pool[poolCursor])
                poolCursor += 1
            } else {
                merged.append(tab)
            }
        }
        tabs = merged
        if let selectedID, let idx = tabs.firstIndex(where: { $0.id == selectedID }) {
            selectedIndex = idx
        }
        notifyUpdated()
    }

    func invalidateAllWebViews() {
        for tab in tabs {
            tab.webController?.cleanup()
            tab.webController = nil
        }
        delegate?.tabManagerDidUpdate(self)
        if let selected = selectedTab {
            delegate?.tabManager(self, didSelect: selected)
        }
    }

    /// Live `WKWebView`s currently attached to tabs.
    var liveWebViews: [WKWebView] {
        tabs.compactMap { $0.webController?.webView }
    }

    func reloadLiveWebViews() {
        for tab in tabs {
            tab.webController?.reload()
        }
    }

    /// Soft caps for live `WKWebView`s (LRU). Keeps URL + navigation history so tabs restore on next open.
    /// Per-Space / mode cap comes from Settings → Clear Option → Active Background Tabs.
    static var maxLiveWebViewsPerAccount: Int { AppSettings.activeBackgroundTabLimit }
    /// Slightly higher ceiling across Spaces so switching accounts does not thrash immediately.
    static var maxLiveWebViewsGlobal: Int {
        let limit = AppSettings.activeBackgroundTabLimit
        return min(8, max(limit, limit * 2))
    }

    /// Drop least-recently-used WebViews over the account / global caps.
    /// - Parameter protecting: Tab that must stay loaded (usually the one about to be shown).
    func evictExcessWebViews(protecting protected: BrowserTab? = nil) {
        let keep = protected ?? selectedTab
        let keepID = keep?.id
        let perAccountCap = Self.maxLiveWebViewsPerAccount
        let globalCap = Self.maxLiveWebViewsGlobal

        func isProtected(_ tab: BrowserTab) -> Bool {
            if tab.id == keepID { return true }
            guard let web = tab.webController else { return false }
            if web.isPictureInPictureActive { return true }
            if PipSession.isOwner(web) { return true }
            return false
        }

        func unload(_ tab: BrowserTab) {
            guard let web = tab.webController else { return }
            if let url = web.webView?.url {
                tab.url = url
                tab.isNewTabPage = false
            }
            if let title = web.webView?.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
                tab.title = title
            }
            if let snapshot = tab.snapshot, AppSettings.showTabsPreviewImages {
                TabSnapshotStore.save(snapshot, for: tab.id)
            }
            web.cleanup()
            tab.webController = nil
        }

        // 1) Current account (same container + browsing mode).
        if let keep {
            let accountLive = tabs.filter { tab in
                guard tab.webController != nil else { return false }
                guard tab.isIncognito == keep.isIncognito else { return false }
                if keep.isIncognito { return true }
                return tab.containerID == keep.containerID
            }
            let accountExcess = accountLive.count - perAccountCap
            if accountExcess > 0 {
                let victims = accountLive
                    .filter { !isProtected($0) }
                    .sorted { $0.lastAccessed < $1.lastAccessed }
                for tab in victims.prefix(accountExcess) {
                    unload(tab)
                }
            }
        }

        // 2) Global cap across all accounts / modes.
        let globalLive = tabs.filter { $0.webController != nil }
        let globalExcess = globalLive.count - globalCap
        if globalExcess > 0 {
            let victims = globalLive
                .filter { !isProtected($0) }
                .sorted { $0.lastAccessed < $1.lastAccessed }
            for tab in victims.prefix(globalExcess) {
                unload(tab)
            }
        }
    }

    // MARK: - Persistence

    private func notifyUpdated() {
        persistContainers()
        delegate?.tabManagerDidUpdate(self)
        persistSessionIfNeeded()
    }

    private func noteActiveContainer(from tab: BrowserTab?) {
        guard let tab, !tab.isIncognito else { return }
        lastActiveContainerID = tab.containerID
        if let id = lastActiveContainerID {
            defaults.set(id.uuidString, forKey: lastContainerKey)
        }
    }

    private func loadPersistedContainers() {
        if let data = defaults.data(forKey: containersKey),
           let saved = try? JSONDecoder().decode([BrowserContainer].self, from: data),
           !saved.isEmpty {
            let deduped = Self.deduplicatedContainers(saved)
            let collapsedDuplicates = deduped.count != saved.count
            containers = deduped
            reindexContainers()
            migrateLegacyDefaultContainersIfNeeded()
            migrateAccountNamesV3IfNeeded()
            if collapsedDuplicates {
                persistContainers()
            }
        } else {
            containers = BrowserContainer.makeDefaults()
            persistContainers()
            defaults.set(true, forKey: containersPresetKey)
            defaults.set(true, forKey: containersPresetV3Key)
        }
        if let raw = defaults.string(forKey: lastContainerKey),
           let id = UUID(uuidString: raw),
           container(id: id) != nil {
            lastActiveContainerID = id
        } else {
            lastActiveContainerID = defaultContainer.id
            defaults.set(defaultContainer.id.uuidString, forKey: lastContainerKey)
        }
    }

    /// Rename factory Default/Work/Personal chips to FB-1/FB-2/Ins-1 and add Ins-2.
    private func migrateLegacyDefaultContainersIfNeeded() {
        let legacyNames: Set<String> = ["default", "work", "personal"]
        let currentNames = Set(containers.map { $0.name.lowercased() })
        guard currentNames == legacyNames else {
            if !defaults.bool(forKey: containersPresetKey) {
                defaults.set(true, forKey: containersPresetKey)
            }
            return
        }

        let rename: [String: String] = [
            "default": "FB-1",
            "work": "FB-2",
            "personal": "Ins-1"
        ]
        for i in containers.indices {
            let key = containers[i].name.lowercased()
            if let next = rename[key] {
                containers[i].name = next
            }
        }

        let desiredOrder = ["FB-1", "FB-2", "Ins-1", "Ins-2"]
        let existing = Set(containers.map(\.name))
        for (offset, name) in desiredOrder.enumerated() where !existing.contains(name) {
            let preset = SpoofLocationPreset.all[offset % SpoofLocationPreset.all.count]
            containers.append(
                BrowserContainer(
                    id: UUID(),
                    name: name,
                    sessionID: UUID(),
                    sortIndex: containers.count,
                    location: preset
                )
            )
        }

        var ordered: [BrowserContainer] = []
        for name in desiredOrder {
            if let match = containers.first(where: { $0.name == name }) {
                ordered.append(match)
            }
        }
        for container in containers where !desiredOrder.contains(container.name) {
            ordered.append(container)
        }
        containers = ordered
        reindexContainers()
        persistContainers()
        defaults.set(true, forKey: containersPresetKey)
    }

    private static let legacyAccountNames: Set<String> = [
        "Default", "default", "FB-1", "FB-2", "Ins-1", "Ins-2"
    ]

    private static let accountRenameV3: [String: String] = [
        "FB-1": "Social 1",
        "FB-2": "Social 2",
        "Ins-1": "Work",
        "Ins-2": "Personal"
    ]

    /// Collapse duplicate UUIDs (can appear after name-only session reconcile). Prefer non-legacy names.
    private static func deduplicatedContainers(_ items: [BrowserContainer]) -> [BrowserContainer] {
        var byID: [UUID: BrowserContainer] = [:]
        var order: [UUID] = []
        for item in items.sorted(by: { $0.sortIndex < $1.sortIndex }) {
            if let existing = byID[item.id] {
                let existingLegacy = legacyAccountNames.contains(existing.name)
                let incomingLegacy = legacyAccountNames.contains(item.name)
                if existingLegacy && !incomingLegacy {
                    byID[item.id] = item
                }
                continue
            }
            order.append(item.id)
            byID[item.id] = item
        }
        return order.enumerated().map { offset, id in
            var copy = byID[id]!
            copy.sortIndex = offset
            return copy
        }
    }

    /// Rename factory FB-1/Ins-* chips to Personal/Work/Social; assign colorIndex if missing.
    private func migrateAccountNamesV3IfNeeded() {
        defer {
            // Ensure every container has a stable colorIndex after load.
            for i in containers.indices where containers[i].colorIndex < 0 {
                containers[i].colorIndex = containers[i].sortIndex
            }
        }
        var changed = false
        // Apply leftover legacy renames even after the v3 flag is set (session can reintroduce FB-1).
        for i in containers.indices {
            if let next = Self.accountRenameV3[containers[i].name] {
                let taken = containers.contains {
                    $0.id != containers[i].id && $0.name.caseInsensitiveCompare(next) == .orderedSame
                }
                if !taken {
                    containers[i].name = next
                    changed = true
                }
            }
        }
        if !defaults.bool(forKey: containersPresetV3Key) {
            for i in containers.indices {
                if containers[i].colorIndex == containers[i].sortIndex || containers[i].colorIndex == 0 {
                    let preferred: [String: Int] = [
                        "Personal": 0, "Work": 1, "Social 1": 2, "Social 2": 3
                    ]
                    if let idx = preferred[containers[i].name] {
                        containers[i].colorIndex = idx
                        changed = true
                    }
                }
            }
            defaults.set(true, forKey: containersPresetV3Key)
        }
        if changed {
            reindexContainers()
            persistContainers()
        }
    }

    private func persistContainers() {
        let payload = sortedContainers
        if let data = try? JSONEncoder().encode(payload) {
            defaults.set(data, forKey: containersKey)
        }
        if let id = lastActiveContainerID ?? Optional(defaultContainer.id) {
            defaults.set(id.uuidString, forKey: lastContainerKey)
        }
    }

    func persistSessionIfNeeded(force: Bool = false) {
        persistSessionWorkItem?.cancel()
        persistSessionWorkItem = nil
        if force {
            flushPersistedSession(synchronizeDefaults: true)
            return
        }
        let work = DispatchWorkItem { [weak self] in
            self?.flushPersistedSession(synchronizeDefaults: false)
        }
        persistSessionWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    private var sessionFileURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent(Self.sessionFileName)
    }

    private func loadSessionData() -> Data? {
        if let data = try? Data(contentsOf: sessionFileURL), !data.isEmpty {
            return data
        }
        if let data = defaults.data(forKey: sessionKey) {
            try? data.write(to: sessionFileURL, options: .atomic)
            defaults.removeObject(forKey: sessionKey)
            return data
        }
        return nil
    }

    private func flushPersistedSession(synchronizeDefaults: Bool) {
        persistContainers()
        let normal = normalTabs
        guard !normal.isEmpty else {
            clearPersistedSession()
            return
        }
        let selectedID = selectedTab.flatMap { $0.isIncognito ? nil : $0.id }
        let index = selectedID.flatMap { id in normal.firstIndex(where: { $0.id == id }) } ?? 0
        let payload = PersistedSession(
            tabs: normal.map {
                PersistedTab(
                    id: $0.id,
                    containerID: $0.containerID,
                    title: $0.title,
                    urlString: $0.url?.absoluteString,
                    isNewTabPage: $0.isNewTabPage,
                    lastAccessed: $0.lastAccessed,
                    userAgentSettings: $0.userAgentSettings,
                    historyURLs: $0.navigationHistory.urls,
                    historyIndex: $0.navigationHistory.index,
                    groupName: containerName(for: $0)
                )
            },
            selectedIndex: index,
            containers: sortedContainers
        )
        if let data = try? JSONEncoder().encode(payload) {
            try? data.write(to: sessionFileURL, options: .atomic)
            defaults.removeObject(forKey: sessionKey)
        }
        if synchronizeDefaults {
            defaults.synchronize()
        }
        var keep = Set<UUID>()
        for tab in normal {
            keep.insert(tab.id)
            if let snapshot = tab.snapshot, AppSettings.showTabsPreviewImages {
                TabSnapshotStore.save(snapshot, for: tab.id)
            }
        }
        TabSnapshotStore.removeAll(except: keep)
    }

    /// Intentional leave with "Close All Tabs on Exit" — next launch starts fresh.
    func markCleanExitAndClearSession() {
        persistSessionWorkItem?.cancel()
        persistSessionWorkItem = nil
        defaults.set(true, forKey: cleanExitKey)
        clearPersistedSession()
        defaults.synchronize()
    }

    func clearPersistedSession() {
        defaults.removeObject(forKey: sessionKey)
        try? FileManager.default.removeItem(at: sessionFileURL)
        TabSnapshotStore.removeAll()
    }

    @discardableResult
    private func restorePersistedSession() -> Bool {
        guard let data = loadSessionData(),
              let session = try? JSONDecoder().decode(PersistedSession.self, from: data),
              !session.tabs.isEmpty else {
            return false
        }

        // Session-embedded containers are authoritative for tab.containerID matching.
        // Separately persisted containers may have been regenerated with new UUIDs.
        if !session.containers.isEmpty {
            containers = reconcileContainers(
                primary: session.containers,
                secondary: containers
            )
        } else if containers.isEmpty {
            containers = Self.migrateContainers(from: session)
        }
        containers = Self.deduplicatedContainers(containers)
        reindexContainers()
        migrateLegacyDefaultContainersIfNeeded()
        // Session may still carry pre-v3 names (FB-1); containers disk already migrated.
        migrateAccountNamesV3IfNeeded()
        LibraryMigration.runIfNeeded(containers: &containers)
        persistContainers()

        let fallbackID = resolvedLastActiveContainerID
        tabs = session.tabs.map {
            let url = $0.urlString.flatMap(URL.init(string:))
            let containerID = $0.resolvedContainerID(
                containers: containers,
                sessionContainers: session.containers,
                fallback: fallbackID
            )
            let tab = BrowserTab(
                id: $0.id,
                containerID: containerID,
                title: $0.title,
                url: url,
                isNewTabPage: url == nil,
                lastAccessed: $0.lastAccessed,
                userAgentSettings: $0.resolvedUserAgentSettings(),
                historyURLs: $0.historyURLs,
                historyIndex: $0.historyIndex
            )
            if AppSettings.showTabsPreviewImages {
                tab.snapshot = TabSnapshotStore.loadMicro(for: $0.id)
            }
            return tab
        }

        // Restore the previously selected tab when possible; otherwise prefer last active container.
        let selectedID = session.tabs.indices.contains(session.selectedIndex)
            ? session.tabs[session.selectedIndex].id
            : nil
        if let selectedID, let selectedIdx = tabs.firstIndex(where: { $0.id == selectedID }) {
            selectedIndex = selectedIdx
        } else if let lastID = lastActiveContainerID,
                  let preferred = tabs.firstIndex(where: { !$0.isIncognito && $0.containerID == lastID }) {
            selectedIndex = preferred
        } else {
            selectedIndex = min(max(0, session.selectedIndex), tabs.count - 1)
        }
        return true
    }

    /// Keep primary (session) IDs/sessionIDs so saved tabs still resolve; append extras by id+name.
    /// Same UUID under a renamed label (FB-1 → Social 1) must not be appended as a second row.
    private func reconcileContainers(primary: [BrowserContainer], secondary: [BrowserContainer]) -> [BrowserContainer] {
        var byID: [UUID: BrowserContainer] = [:]
        var order: [UUID] = []
        for item in primary.sorted(by: { $0.sortIndex < $1.sortIndex }) {
            guard byID[item.id] == nil else { continue }
            order.append(item.id)
            byID[item.id] = item
        }
        var knownNames = Set(byID.values.map { $0.name.lowercased() })
        for extra in secondary.sorted(by: { $0.sortIndex < $1.sortIndex }) {
            if var existing = byID[extra.id] {
                // Same account: keep session identity, adopt migrated display name/color from disk.
                if Self.legacyAccountNames.contains(existing.name),
                   !Self.legacyAccountNames.contains(extra.name) {
                    knownNames.remove(existing.name.lowercased())
                    existing.name = extra.name
                    existing.colorIndex = extra.colorIndex
                    existing.customColorHex = extra.customColorHex
                    byID[extra.id] = existing
                    knownNames.insert(extra.name.lowercased())
                }
                continue
            }
            if knownNames.contains(extra.name.lowercased()) { continue }
            byID[extra.id] = extra
            order.append(extra.id)
            knownNames.insert(extra.name.lowercased())
        }
        return order.enumerated().map { offset, id in
            var copy = byID[id]!
            copy.sortIndex = offset
            return copy
        }
    }

    /// Tab count shown on the toolbar badge for the current browsing context.
    /// Only counts the current space's real pages (excludes blank New Tab pages).
    func toolbarTabCount(incognito: Bool) -> Int {
        if incognito {
            return max(incognitoTabs.filter { !$0.isNewTabPage }.count, 1)
        }
        let containerID = selectedTab.flatMap { $0.isIncognito ? nil : $0.containerID }
            ?? resolvedLastActiveContainerID
        let count = normalTabs.filter {
            $0.containerID == containerID && !$0.isNewTabPage
        }.count
        return max(count, 1)
    }

    private static func migrateContainers(from session: PersistedSession) -> [BrowserContainer] {
        var names = session.legacyGroupNames
        if names.isEmpty { names = ["FB-1", "FB-2", "Ins-1", "Ins-2"] }
        if !names.contains(where: { $0.caseInsensitiveCompare("FB-1") == .orderedSame }) {
            names.insert("FB-1", at: 0)
        }
        return names.enumerated().map { offset, name in
            let preset = SpoofLocationPreset.all[offset % SpoofLocationPreset.all.count]
            return BrowserContainer(
                id: UUID(),
                name: name,
                sessionID: UUID(),
                sortIndex: offset,
                location: preset
            )
        }
    }
}

private struct PersistedSession: Codable {
    var tabs: [PersistedTab]
    var selectedIndex: Int
    var containers: [BrowserContainer]
    /// Legacy field from string-based groups.
    var groupNames: [String]?

    var legacyGroupNames: [String] { groupNames ?? [] }

    enum CodingKeys: String, CodingKey {
        case tabs, selectedIndex, containers, groupNames
    }

    init(tabs: [PersistedTab], selectedIndex: Int, containers: [BrowserContainer]) {
        self.tabs = tabs
        self.selectedIndex = selectedIndex
        self.containers = containers
        self.groupNames = nil
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tabs = try c.decode([PersistedTab].self, forKey: .tabs)
        selectedIndex = try c.decode(Int.self, forKey: .selectedIndex)
        containers = try c.decodeIfPresent([BrowserContainer].self, forKey: .containers) ?? []
        groupNames = try c.decodeIfPresent([String].self, forKey: .groupNames)
    }
}

private struct PersistedTab: Codable {
    let id: UUID
    var containerID: UUID?
    var title: String
    var urlString: String?
    var isNewTabPage: Bool
    var lastAccessed: Date
    var userAgentMode: UserAgentMode
    var customUserAgent: String?
    var customProfile: CustomUserAgentProfile?
    var historyURLs: [String]
    var historyIndex: Int
    /// Legacy fields.
    var preferDesktop: Bool?
    var sessionID: UUID?
    var groupName: String?

    enum CodingKeys: String, CodingKey {
        case id, containerID, title, urlString, isNewTabPage, lastAccessed
        case userAgentMode, customUserAgent, customProfile, preferDesktop
        case historyURLs, historyIndex, sessionID, groupName
    }

    init(
        id: UUID,
        containerID: UUID,
        title: String,
        urlString: String?,
        isNewTabPage: Bool,
        lastAccessed: Date,
        userAgentSettings: TabUserAgentSettings,
        historyURLs: [String] = [],
        historyIndex: Int = -1,
        groupName: String? = nil
    ) {
        self.id = id
        self.containerID = containerID
        self.title = title
        self.urlString = urlString
        self.isNewTabPage = isNewTabPage
        self.lastAccessed = lastAccessed
        self.userAgentMode = userAgentSettings.userAgentMode
        self.customUserAgent = userAgentSettings.customUserAgent
        self.customProfile = userAgentSettings.customProfile
        self.historyURLs = historyURLs
        self.historyIndex = historyIndex
        self.preferDesktop = nil
        self.sessionID = nil
        self.groupName = groupName
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        containerID = try c.decodeIfPresent(UUID.self, forKey: .containerID)
        title = try c.decode(String.self, forKey: .title)
        urlString = try c.decodeIfPresent(String.self, forKey: .urlString)
        isNewTabPage = try c.decode(Bool.self, forKey: .isNewTabPage)
        lastAccessed = try c.decode(Date.self, forKey: .lastAccessed)
        if let mode = try c.decodeIfPresent(UserAgentMode.self, forKey: .userAgentMode) {
            userAgentMode = mode
            customUserAgent = try c.decodeIfPresent(String.self, forKey: .customUserAgent)
            customProfile = try c.decodeIfPresent(CustomUserAgentProfile.self, forKey: .customProfile)
        } else {
            let legacyDesktop = try c.decodeIfPresent(Bool.self, forKey: .preferDesktop) ?? false
            let migrated = TabUserAgentSettings.migrated(preferDesktop: legacyDesktop)
            userAgentMode = migrated.userAgentMode
            customUserAgent = migrated.customUserAgent
            customProfile = migrated.customProfile
        }
        historyURLs = try c.decodeIfPresent([String].self, forKey: .historyURLs) ?? []
        historyIndex = try c.decodeIfPresent(Int.self, forKey: .historyIndex) ?? -1
        preferDesktop = try c.decodeIfPresent(Bool.self, forKey: .preferDesktop)
        sessionID = try c.decodeIfPresent(UUID.self, forKey: .sessionID)
        groupName = try c.decodeIfPresent(String.self, forKey: .groupName)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(containerID, forKey: .containerID)
        try c.encode(title, forKey: .title)
        try c.encodeIfPresent(urlString, forKey: .urlString)
        try c.encode(isNewTabPage, forKey: .isNewTabPage)
        try c.encode(lastAccessed, forKey: .lastAccessed)
        try c.encode(userAgentMode, forKey: .userAgentMode)
        try c.encodeIfPresent(customUserAgent, forKey: .customUserAgent)
        try c.encodeIfPresent(customProfile, forKey: .customProfile)
        try c.encode(historyURLs, forKey: .historyURLs)
        try c.encode(historyIndex, forKey: .historyIndex)
        if let groupName { try c.encode(groupName, forKey: .groupName) }
    }

    func resolvedUserAgentSettings() -> TabUserAgentSettings {
        TabUserAgentSettings(
            userAgentMode: userAgentMode,
            customUserAgent: customUserAgent,
            customProfile: customProfile
        )
    }

    func resolvedContainerID(
        containers: [BrowserContainer],
        sessionContainers: [BrowserContainer] = [],
        fallback: UUID
    ) -> UUID {
        if let containerID, containers.contains(where: { $0.id == containerID }) {
            return containerID
        }
        // Map via the name of the container that originally owned this ID in the saved session.
        if let containerID,
           let named = sessionContainers.first(where: { $0.id == containerID }),
           let match = containers.first(where: { $0.name.caseInsensitiveCompare(named.name) == .orderedSame }) {
            return match.id
        }
        if let groupName,
           let match = containers.first(where: { $0.name.caseInsensitiveCompare(groupName) == .orderedSame }) {
            return match.id
        }
        return fallback
    }
}
