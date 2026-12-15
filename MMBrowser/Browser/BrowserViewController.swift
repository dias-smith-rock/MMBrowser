import UIKit
import SnapKit
import AVKit
import MessageUI

final class BrowserViewController: UIViewController {
    let tabManager = TabManager()

    private let statusBarFill = UIView()
    private let contentClipView = UIView()
    private let contentContainer = UIView()
    private let adjacentTabPreview = UIImageView()
    private var preparedAdjacentTabOffset: Int?
    private let addressBar = AddressBarView()
    private let toolbar = BottomToolbarView()
    private let chromeHost = BrowserChromeView()
    private let chromeCard = UIView()
    private let chromeStack = UIStackView()
    private let addressSuggestions = AddressBarSuggestionsView()
    /// Shown only while loading AND bottom chrome is collapsed.

    private var accountHubController: AccountHubViewController?
    private var privateNewTabController: PrivateNewTabViewController?
    private var currentContent: UIViewController?

    private var chromeBottomConstraint: Constraint?
    private var chromeHeightConstraint: Constraint?
    private var contentTopConstraint: Constraint?
    private var isChromeCollapsed = false
    /// Tab to restore when user taps Back on Home after leaving a webpage via Home/Back.
    private var chromeReturnTabID: UUID?
    private var scrollAccumulator: CGFloat = 0
    private let chromeScrollThreshold: CGFloat = 10
    /// Blocks scroll→chrome feedback while we resize chrome or nudge `contentOffset`.
    private var isAdjustingChromeLayout = false
    /// Space Hub NTP hides the bottom address bar + toolbar entirely.
    private var isBrowserChromeHiddenForHub = false
    /// H5 games / fixed pages: hide address + toolbar; restore via floating chip.
    private var isImmersiveBrowsing = false
    private let chromeBubble = ChromeBubbleView()
    private var chromeBubbleCenter: CGPoint?
    private static let chromeBubbleCenterXKey = "browser.chromeBubble.centerX"
    private static let chromeBubbleCenterYKey = "browser.chromeBubble.centerY"
    private var isPageLoading = false
    private var pageLoadProgress: Double = 0
    /// Keyboard overlap with this view (from bottom), in view coordinates.
    private var keyboardOverlap: CGFloat = 0
    /// Home-indicator inset captured while active. Background resume briefly reports 0 and would jump the bar.
    private var stableSafeBottom: CGFloat = 0
    private var backHistoryMenuView: UIView?
    /// Outside tap/pan recognizers that dismiss the Back history menu without blocking page gestures.
    private var backHistoryDismissGestures: [UIGestureRecognizer] = []
    private weak var backHistoryObservedScrollView: UIScrollView?

    private var didAttemptOnboarding = false
    /// Keeps sticky PiP advancing to the next video while JS timers are throttled in background.
    private var stickyPipBackgroundTimer: Timer?
    private var stickyPipBackgroundTask = UIBackgroundTaskIdentifier.invalid
    private var webViewRebuildWorkItem: DispatchWorkItem?
    private var contentRulesRefreshWorkItem: DispatchWorkItem?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = BrowserTheme.background
        overrideUserInterfaceStyle = BrowserTheme.preferredUserInterfaceStyle
        tabManager.delegate = self
        setupChrome()
        showSelectedTab()
        NotificationCenter.default.addObserver(self, selector: #selector(trackerChanged), name: .trackerProtectionChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(accurateBlockCountChanged), name: .accurateBlockCountChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(noImagesChanged), name: .noImagesChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(rebuildWebViews), name: .shortsFocusChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(rebuildWebViews), name: .youtubeAdShieldChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(rebuildWebViews), name: .facebookSponsoredFilterChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(rebuildWebViews), name: .mediaPlaybackSettingsChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(contentRulesChanged), name: .filterManifestUpdated, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(rebuildWebViews), name: .locationPrivacyChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(rebuildWebViews), name: .globalPrivacyControlChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(contentRulesChanged), name: SiteBlockingStore.changed, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(handleClearOptionSessionCleanup), name: .clearOptionSessionCleanup, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(handleClearOptionSettingsChanged), name: .clearOptionSettingsChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(themeChanged), name: .themeDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(homeSettingsChanged), name: .homeSettingsChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillChange(_:)), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillHide(_:)), name: UIResponder.keyboardWillHideNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(appDidEnterBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(appWillEnterForeground), name: UIApplication.willEnterForegroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(appDidBecomeActive), name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(appLockSessionDidChange), name: .appLockSessionDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(pipProbeDumpTabs(_:)), name: PipProbe.dumpTabsNotification, object: nil)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleFeatureDiscoveryMediaStarted),
            name: .featureDiscoveryMediaStarted,
            object: nil
        )
        NotificationCenter.default.addObserver(self, selector: #selector(downloadDidFinish(_:)), name: DownloadManager.didFinishNotification, object: nil)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(openDownloadsFromNotification),
            name: DownloadLocalNotifications.openDownloadsNotification,
            object: nil
        )
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        updateChromeBottomOffset(animated: false)
        updateWebChromeContentInset()
    }

    /// Last host size we used for PiP clamp — skip work when Duo only re-layouts at same size.
    private var lastPipHostLayoutSize: CGSize = .zero

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        addressBar.relayoutCleanerFloatingBarIfNeeded()
        // iPhone Duo fold/unfold and Split View resize the scene mid-session.
        let size = CGSize(width: view.bounds.width.rounded(), height: view.bounds.height.rounded())
        guard size != lastPipHostLayoutSize else { return }
        lastPipHostLayoutSize = size
        CustomPipController.shared.relayoutForHostBoundsChange()
        layoutChromeBubbleIfNeeded()
    }

    override func viewWillTransition(
        to size: CGSize,
        with coordinator: UIViewControllerTransitionCoordinator
    ) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: { [weak self] _ in
            self?.updateWebChromeContentInset()
            self?.addressBar.relayoutCleanerFloatingBarIfNeeded()
            CustomPipController.shared.relayoutForHostBoundsChange()
        }, completion: { [weak self] _ in
            self?.updateWebChromeContentInset()
            self?.addressBar.relayoutCleanerFloatingBarIfNeeded()
            CustomPipController.shared.relayoutForHostBoundsChange()
        })
    }

    @objc private func downloadDidFinish(_ note: Notification) {
        guard UIApplication.shared.applicationState == .active else { return }
        guard let item = note.userInfo?["item"] as? DownloadItem else { return }
        switch item.status {
        case .completed:
            let isVideo = (item.mimeType?.lowercased().hasPrefix("video/") == true)
                || ["mp4", "mov", "m4v", "webm"].contains(
                    (item.fileName as NSString).pathExtension.lowercased()
                )
            if isVideo, FileManager.default.fileExists(atPath: item.fileURL.path) {
                Toast.show(
                    "Downloaded \(item.fileName)",
                    from: self,
                    actionTitle: "Play",
                    action: { [weak self] in
                        self?.playDownloadedFile(item)
                    },
                    duration: 4.5
                )
            } else {
                Toast.show("Downloaded \(item.fileName)", from: self)
            }
        case .failed:
            let detail = (item.errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "Unknown error"
            Toast.show("Download failed · \(detail)", from: self)
        default:
            break
        }
    }

    private var offlinePlayStatusObserver: NSKeyValueObservation?
    private var offlinePlayItem: AVPlayerItem?

    private func playDownloadedFile(_ item: DownloadItem) {
        var probe = PageMediaProbe.fileProbeSummary(at: item.fileURL)
        probe["file"] = item.fileName
        probe["mime"] = item.mimeType ?? ""
        probe["source"] = item.sourceURL
        PageMediaProbe.log("play.begin", probe)

        guard FileManager.default.fileExists(atPath: item.fileURL.path) else {
            PageMediaProbe.log("play.fail", ["why": "missing", "file": item.fileName])
            Toast.show("File missing", from: self)
            return
        }
        let playerItem = AVPlayerItem(url: item.fileURL)
        offlinePlayItem = playerItem
        offlinePlayStatusObserver = playerItem.observe(\.status, options: [.initial, .new]) { item, _ in
            let name = (item.asset as? AVURLAsset)?.url.lastPathComponent ?? "?"
            switch item.status {
            case .readyToPlay:
                PageMediaProbe.log("play.ready", [
                    "file": name,
                    "duration": CMTimeGetSeconds(item.duration)
                ])
            case .failed:
                let err = item.error as NSError?
                PageMediaProbe.log("play.fail", [
                    "why": "avplayer",
                    "file": name,
                    "domain": err?.domain ?? "",
                    "code": err?.code ?? 0,
                    "error": err?.localizedDescription ?? "unknown"
                ])
            case .unknown:
                PageMediaProbe.log("play.status", ["status": "unknown", "file": name])
            @unknown default:
                PageMediaProbe.log("play.status", ["status": "other", "file": name])
            }
        }
        let player = AVPlayer(playerItem: playerItem)
        let controller = AVPlayerViewController()
        controller.player = player
        let presentPlayer = { [weak self] in
            guard let self else { return }
            self.present(controller, animated: true) {
                PageMediaProbe.log("play.presented", ["file": item.fileName])
                player.play()
            }
        }
        if presentedViewController != nil {
            dismiss(animated: false, completion: presentPlayer)
        } else {
            presentPlayer()
        }
    }

    @objc private func openDownloadsFromNotification() {
        if tabManager.selectedTab?.isIncognito == true {
            Toast.show("Downloads are disabled in Private Browsing", from: self)
            return
        }
        // Dismiss any presented sheets so Downloads can present cleanly.
        if presentedViewController != nil {
            dismiss(animated: false) { [weak self] in
                self?.openDownloads()
            }
        } else {
            openDownloads()
        }
    }

    @objc private func pipProbeDumpTabs(_ note: Notification) {
        let reason = (note.userInfo?["reason"] as? String) ?? "?"
        let rows: [[String: Any]] = tabManager.tabs.enumerated().map { idx, tab in
            [
                "i": idx,
                "host": tab.url?.host ?? (tab.isNewTabPage ? "ntp" : "?"),
                "incognito": tab.isIncognito,
                "selected": idx == tabManager.selectedIndex,
                "nativePip": tab.webController?.isPictureInPictureActive ?? false,
                "hasWeb": tab.webController != nil,
                "isMusic": YouTubeDarkMode.isYouTubeMusic(tab.url)
            ]
        }
        PipProbe.log("tabs.dump", [
            "reason": reason,
            "sticky": AppSettings.stickyPictureInPicture,
            "selected": tabManager.selectedIndex,
            "count": tabManager.tabs.count,
            "tabs": rows
        ])
    }

    @objc private func appDidEnterBackground() {
        let pipOwner = PipSession.owner
        let pipActive = (pipOwner?.isPictureInPictureActive == true)
            || tabManager.tabs.contains { $0.webController?.isPictureInPictureActive == true }

        // While system PiP owns audio, do not touch AVAudioSession or snapshot any WebView —
        // both cause a noticeable hitch in the floating video on suspend.
        if pipActive {
            startStickyPipBackgroundKeepAlive()
            // Persist already-captured previews only.
            if !AppSettings.closeAllTabsOnExit, AppSettings.showTabsPreviewImages {
                for tab in tabManager.tabs where !tab.isIncognito && !tab.isNewTabPage {
                    if let snapshot = tab.snapshot {
                        TabSnapshotStore.save(snapshot, for: tab.id)
                    }
                }
            }
            HistoryStore.shared.flush()
            tabManager.persistSessionIfNeeded(force: true)
            return
        }

        // Only the selected tab may keep playing in app background (inactive tabs stay paused).
        if let selected = tabManager.selectedTab,
           selected.webController?.needsBackgroundMediaKeepAlive == true {
            MediaPlaybackSupport.keepBackgroundMediaAlive(in: selected.webController?.webView)
        }

        // Refresh previews for live tabs so thumbnails survive relaunch.
        guard !AppSettings.closeAllTabsOnExit, AppSettings.showTabsPreviewImages else {
            HistoryStore.shared.flush()
            tabManager.persistSessionIfNeeded(force: true)
            return
        }
        var bgTask = UIBackgroundTaskIdentifier.invalid
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "PersistTabSnapshots") {
            if bgTask != .invalid {
                UIApplication.shared.endBackgroundTask(bgTask)
                bgTask = .invalid
            }
        }
        let snapshotTabs = tabManager.tabs.filter { !$0.isIncognito && !$0.isNewTabPage }
        captureSnapshotsSerially(tabs: snapshotTabs, index: 0) { [weak self] in
            guard let self else { return }
            HistoryStore.shared.flush()
            self.tabManager.persistSessionIfNeeded(force: true)
            if bgTask != .invalid {
                UIApplication.shared.endBackgroundTask(bgTask)
                bgTask = .invalid
            }
        }
    }

    @objc private func appWillEnterForeground() {
        stopStickyPipBackgroundKeepAlive()
        restoreChromeAfterResume()
    }

    @objc private func appDidBecomeActive() {
        DefaultBrowserFeature.refreshStatusIfNeeded()
        restoreChromeAfterResume()
        DispatchQueue.main.async { [weak self] in
            self?.restoreChromeAfterResume()
        }
    }

    /// Drop a phantom keyboard lift and re-pin chrome using the last real home-indicator inset.
    private func restoreChromeAfterResume() {
        guard !browserHasActiveTextInput() else { return }
        guard keyboardOverlap > 0 else {
            updateChromeBottomOffset(animated: false)
            return
        }
        keyboardOverlap = 0
        updateChromeBottomOffset(animated: false)
    }

    private func browserHasActiveTextInput() -> Bool {
        if addressBar.textField.isFirstResponder { return true }
        if let webView = tabManager.selectedTab?.webController?.webView,
           Self.subtreeContainsFirstResponder(webView) {
            return true
        }
        return false
    }

    private static func subtreeContainsFirstResponder(_ view: UIView) -> Bool {
        if view.isFirstResponder { return true }
        for subview in view.subviews where subtreeContainsFirstResponder(subview) {
            return true
        }
        return false
    }

    /// Bottom inset for chrome. Ignores the 0 that iOS reports while inactive, and keyboard-sized spikes.
    private func effectiveSafeBottom() -> CGFloat {
        let bottom = view.safeAreaInsets.bottom
        let looksLikeHomeIndicator = bottom > 1 && bottom < 80
        if looksLikeHomeIndicator {
            stableSafeBottom = bottom
            return bottom
        }
        if stableSafeBottom > 1 {
            return stableSafeBottom
        }
        return bottom
    }

    @objc private func appLockSessionDidChange() {
        leaveProtectedSpacesIfNeeded()
        refreshAccountChip()
    }

    /// In a Second Lock (decoy) session, leave any locked Space so it cannot stay on screen.
    private func leaveProtectedSpacesIfNeeded() {
        guard AppLockCoordinator.shared.hidesProtectedContent else { return }
        let visible = tabManager.visibleContainers
        guard let selected = tabManager.selectedTab, !selected.isIncognito else { return }
        if SpaceLockStore.isConfigured(selected.containerID) {
            if let fallback = visible.first {
                _ = tabManager.switchToAccount(fallback.id)
                showSelectedTab()
            }
        }
    }

    /// Native timer + background task so sticky PiP can hand off to the next video after `ended`
    /// (page `setTimeout` is heavily throttled while suspended).
    /// While PiP is healthy/playing, the page script no-ops — avoids play↔pause thrash.
    private func startStickyPipBackgroundKeepAlive() {
        stopStickyPipBackgroundKeepAlive()
        guard AppSettings.pictureInPictureEnabled, AppSettings.stickyPictureInPicture else { return }
        guard let owner = PipSession.owner, owner.webView != nil else { return }

        stickyPipBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "StickyPipNext") { [weak self] in
            self?.stopStickyPipBackgroundKeepAlive()
        }
        var ticks = 0
        // ≤ ~20s total; JS tick no-ops when PiP playback is already healthy.
        let timer = Timer(timeInterval: 3.5, repeats: true) { [weak self] t in
            guard let self else {
                t.invalidate()
                return
            }
            ticks += 1
            guard ticks <= 6,
                  AppSettings.stickyPictureInPicture,
                  let owner = PipSession.owner else {
                self.stopStickyPipBackgroundKeepAlive()
                return
            }
            // Single reinforce path (no-ops when PiP is already playing).
            MediaPlaybackSupport.reinforcePictureInPictureIfNeeded(in: owner.webView)
        }
        stickyPipBackgroundTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopStickyPipBackgroundKeepAlive() {
        stickyPipBackgroundTimer?.invalidate()
        stickyPipBackgroundTimer = nil
        if stickyPipBackgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(stickyPipBackgroundTask)
            stickyPipBackgroundTask = .invalid
        }
    }

    @objc private func themeChanged() {
        overrideUserInterfaceStyle = BrowserTheme.preferredUserInterfaceStyle
        let isPrivate = tabManager.selectedTab?.isIncognito == true
        applyPrivateChrome(isPrivate)
        accountHubController?.reloadFromExternalChange()
        privateNewTabController?.applyTheme()
    }

    @objc private func homeSettingsChanged() {
        let isPrivate = tabManager.selectedTab?.isIncognito == true
        applyPrivateChrome(isPrivate)
        accountHubController?.reloadFromExternalChange()
        privateNewTabController?.applyTheme()
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        // Keep the visible tab; reclaim everything else under the normal LRU caps.
        tabManager.evictExcessWebViews(protecting: tabManager.selectedTab)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !didAttemptOnboarding else { return }
        didAttemptOnboarding = true
        #if DEBUG
        presentOnboarding()
        #else
        if !AppSettings.didShowOnboarding {
            presentOnboarding()
        } else {
            PremiumCoordinator.presentColdStartIfNeeded(from: self)
            scheduleCompetitivePrompts()
        }
        #endif
    }

    /// Called when entering background so tab/container state is on disk before cleanup.
    func persistSessionForBackground() {
        tabManager.persistSessionIfNeeded()
    }

    /// Opens an external `http`/`https` link (default-browser / universal open).
    func handleIncomingURL(_ url: URL) {
        let scheme = url.scheme?.lowercased() ?? ""
        guard scheme == "http" || scheme == "https" else { return }
        AppAnalytics.logExternalOpen(url: url)
        // Dismiss lightweight chrome that would block the new page.
        if presentedViewController is MenuViewController
            || presentedViewController is UIAlertController {
            presentedViewController?.dismiss(animated: false)
        }
        openURLInNewTab(url)
    }

    @objc private func handleClearOptionSessionCleanup() {
        guard AppSettings.closeAllTabsOnExit else { return }
        // Never dismiss first-run onboarding / other setup sheets on session cleanup.
        #if !DEBUG
        if !AppSettings.didShowOnboarding { return }
        #endif
        if presentedViewController is OnboardingViewController
            || presentedViewController is FeatureHighlightsViewController {
            return
        }
        presentedViewController?.dismiss(animated: false)
        tabManager.closeAllTabsAndReset()
        showSelectedTab()
        refreshToolbar()
    }

    @objc private func handleClearOptionSettingsChanged() {
        if !AppSettings.showTabsPreviewImages {
            tabManager.clearAllSnapshots()
        }
        // Apply a newly lowered Active Background Tabs limit immediately.
        tabManager.evictExcessWebViews(protecting: tabManager.selectedTab)
        // Keep persisting while browsing so crash recovery still works when
        // "Close All Tabs on Exit" is enabled; that option only clears on leave.
        tabManager.persistSessionIfNeeded()
    }

    @objc private func trackerChanged() {
        scheduleContentRulesRefresh()
    }

    @objc private func contentRulesChanged() {
        scheduleContentRulesRefresh()
    }

    @objc private func accurateBlockCountChanged() {
        scheduleFullWebViewRebuild()
    }

    @objc private func noImagesChanged() {
        // Image-block user script is baked at WebView creation; recreate after debounce.
        scheduleFullWebViewRebuild()
    }

    @objc private func rebuildWebViews() {
        scheduleFullWebViewRebuild()
    }

    /// Debounced destroy/recreate — needed when document-start scripts / handlers change.
    private func scheduleFullWebViewRebuild() {
        contentRulesRefreshWorkItem?.cancel()
        contentRulesRefreshWorkItem = nil
        webViewRebuildWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.webViewRebuildWorkItem = nil
            self.tabManager.invalidateAllWebViews()
            self.showSelectedTab()
        }
        webViewRebuildWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    /// Debounced hot-swap of WK content rule lists + reload live tabs (no WebView destroy).
    private func scheduleContentRulesRefresh() {
        guard webViewRebuildWorkItem == nil else { return }
        contentRulesRefreshWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.contentRulesRefreshWorkItem = nil
            let webs = self.tabManager.liveWebViews
            guard !webs.isEmpty else {
                self.addressBar.setBlockCount(0)
                return
            }
            AdBlockManager.shared.refreshContentRuleLists(on: webs) { [weak self] in
                guard let self else { return }
                self.addressBar.setBlockCount(0)
                self.tabManager.reloadLiveWebViews()
            }
        }
        contentRulesRefreshWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    /// First-run: Feature Highlights (replaces the old Spaces carousel).
    /// DEBUG always presents so copy / art can be iterated without resetting defaults.
    private func presentOnboarding() {
        let highlights = FeatureHighlightsViewController()
        highlights.modalPresentationStyle = .fullScreen
        highlights.onFinished = { [weak self, weak highlights] in
            AppSettings.didShowOnboarding = true
            AppSettings.didShowFeatureHighlights = true
            AppAnalytics.logOnboardingComplete()
            let continueFlow = { [weak self] in
                self?.maybeShowAddressBarSwipeTip()
                self?.accountHubController?.reloadFromExternalChange()
                // Split View Wow waits until the first toolbar / page-menu tap.
                self?.continueAfterFirstRun()
            }
            if highlights?.presentingViewController != nil {
                highlights?.dismiss(animated: true, completion: continueFlow)
            } else {
                continueFlow()
            }
        }
        present(highlights, animated: true)
        AppAnalytics.logTipShown(tipID: "feature_highlights")
    }

    /// First tap on the toolbar page menu → Split View Wow (once).
    @discardableResult
    private func maybeShowAccountWow(thenOpenMenu: Bool) -> Bool {
        guard !UserDefaults.standard.bool(forKey: ContainerScope.didShowAccountWowKey) else {
            return false
        }
        let wow = AccountOnboardingWowViewController(tabManager: tabManager)
        wow.onFinished = { [weak self, weak wow] in
            wow?.dismiss(animated: true) {
                self?.maybeShowAccountChipTip()
                if thenOpenMenu {
                    self?.presentPageRichMenu()
                }
            }
        }
        wow.onStartedSplitDemo = { [weak self] in
            // Split View dismisses the whole modal chain; tip not needed after a live demo.
            UserDefaults.standard.set(false, forKey: ContainerScope.needsAccountChipTipKey)
            self?.refreshAccountChip()
        }
        present(wow, animated: true)
        return true
    }

    /// After Feature Highlights — no VIP pitch on install day.
    private func continueAfterFirstRun() {
        PremiumCoordinator.presentColdStartIfNeeded(from: self)
        scheduleCompetitivePrompts()
    }

    private func scheduleCompetitivePrompts() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            self?.maybePresentCompetitivePrompts()
        }
    }

    private func maybePresentCompetitivePrompts() {
        guard presentedViewController == nil else { return }
        guard AppSettings.didShowFeatureHighlights else { return }
        guard !AppSettings.didShowSearchPrivacyPrompt else {
            maybePresentDefaultBrowserPrompt()
            return
        }
        let prompt = SearchPrivacyPromptViewController(currentEngineID: AppSettings.searchEngineID)
        prompt.onFinished = { [weak self] in
            self?.maybePresentDefaultBrowserPrompt()
        }
        present(prompt, animated: true)
    }

    private func maybePresentDefaultBrowserPrompt() {
        guard presentedViewController == nil else { return }
        guard DefaultBrowserFeature.shouldShowSetDefaultPrompt, !AppSettings.didShowDefaultBrowserPrompt else { return }
        let days = Date().timeIntervalSince(AppSettings.firstLaunchDate) / 86_400
        let inWindow = days >= 1 && days <= 3
        let hasSecondSpace = tabManager.sortedContainers.count >= 2
        guard inWindow || hasSecondSpace else { return }
        AppSettings.didShowDefaultBrowserPrompt = true
        let alert = UIAlertController(
            title: "把 X Browser 设为默认浏览器".l10n,
            message: "Keep Spaces, blocking, and locks when you tap links from Mail or Messages.",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "Not now", style: .cancel))
        alert.addAction(UIAlertAction(title: "Open Settings", style: .default) { [weak self] _ in
            self?.openDefaultBrowserSettings()
        })
        present(alert, animated: true)
    }

    private func maybeShowAccountChipTip() {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: ContainerScope.needsAccountChipTipKey),
              !defaults.bool(forKey: ContainerScope.didShowAccountChipTipKey) else { return }
        defaults.set(true, forKey: ContainerScope.didShowAccountChipTipKey)
        defaults.set(false, forKey: ContainerScope.needsAccountChipTipKey)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            guard let self else { return }
            Toast.show("Tap the space chip to switch identities — long-press for the previous space", from: self)
        }
    }

    private func maybeShowAdsDiscoveryTip() {
        guard AppSettings.didShowFeatureHighlights else { return }
        guard !AppSettings.didShowAdsDiscoveryTip else { return }
        guard AppSettings.trackerProtectionEnabled else { return }
        guard presentedViewController == nil, addressBarSwipeTip == nil else { return }
        AppSettings.didShowAdsDiscoveryTip = true
        Toast.show(
            "Shield on — ads, trackers, and many pop-ups are blocked. Fewer YouTube video ads is in Settings.",
            from: self
        )
        AppAnalytics.logTipShown(tipID: "ads_discovery")
    }

    @objc private func handleFeatureDiscoveryMediaStarted() {
        maybeShowBackgroundAudioTip()
    }

    private func maybeShowBackgroundAudioTip() {
        guard AppSettings.didShowFeatureHighlights else { return }
        guard !AppSettings.didShowBackgroundAudioTip else { return }
        guard AppSettings.backgroundAudioEnabled else { return }
        guard presentedViewController == nil, addressBarSwipeTip == nil else { return }
        AppSettings.didShowBackgroundAudioTip = true
        Toast.show(
            "Background Audio is on — leave the app or lock the screen and supported media can keep playing.",
            from: self
        )
        AppAnalytics.logTipShown(tipID: "background_audio_discovery")
    }

    func presentDualAccountCompare(leftID: UUID? = nil, rightID: UUID? = nil) {
        let containers = tabManager.visibleContainers
        guard containers.count >= 2 else {
            Toast.show("Add another space first", from: self)
            return
        }
        AppAnalytics.logSplitView(action: "open", spaceCount: containers.count)

        let currentID = tabManager.selectedTab.flatMap { $0.isIncognito ? nil : $0.containerID }
            ?? tabManager.resolvedLastActiveContainerID
        let left = containers.first(where: { $0.id == leftID })
            ?? containers.first(where: { $0.id == currentID })
            ?? containers[0]
        let right = containers.first(where: { $0.id == rightID && $0.id != left.id })
            ?? containers.first(where: { $0.id != left.id })
            ?? containers[1]

        let url: URL = {
            if let selected = tabManager.selectedTab, !selected.isIncognito, let page = selected.url {
                return page
            }
            return URL(string: "https://www.google.com")!
        }()
        let compare = DualAccountCompareViewController(
            tabManager: tabManager,
            leftContainer: left,
            rightContainer: right,
            url: url
        )
        compare.delegate = self
        compare.modalPresentationStyle = .fullScreen
        present(compare, animated: true)
    }

    private func setupChrome() {
        contentClipView.backgroundColor = BrowserTheme.background
        contentClipView.clipsToBounds = true
        contentContainer.backgroundColor = BrowserTheme.background
        adjacentTabPreview.contentMode = .scaleAspectFill
        adjacentTabPreview.clipsToBounds = true
        adjacentTabPreview.isHidden = true
        addressBar.delegate = self
        addressBar.cleanerOverlayHost = view
        toolbar.delegate = self
        addressSuggestions.delegate = self

        chromeStack.axis = .vertical
        chromeStack.alignment = .fill
        chromeStack.spacing = 4
        chromeStack.addArrangedSubview(addressBar)
        chromeStack.addArrangedSubview(toolbar)

        chromeCard.backgroundColor = BrowserTheme.spaceElevatedColor(spaceColor: nil)
        chromeCard.layer.cornerRadius = 28
        chromeCard.layer.cornerCurve = .continuous
        chromeCard.clipsToBounds = true
        chromeCard.addSubview(chromeStack)

        chromeHost.backgroundColor = .clear
        chromeHost.clipsToBounds = false
        chromeHost.addSubview(chromeCard)

        statusBarFill.backgroundColor = BrowserTheme.background
        view.addSubview(statusBarFill)
        view.addSubview(contentClipView)
        contentClipView.addSubview(contentContainer)
        contentClipView.addSubview(adjacentTabPreview)
        view.addSubview(chromeHost)
        view.addSubview(addressSuggestions)
        configureChromeBubble()
        view.addSubview(chromeBubble)

        addressBar.snp.makeConstraints { make in
            make.height.equalTo(BrowserTheme.addressBarHeight)
        }
        toolbar.snp.makeConstraints { make in
            // Below required so the stack can collapse this row while scrolling.
            make.height.equalTo(BrowserTheme.toolbarHeight).priority(999)
        }
        statusBarFill.snp.makeConstraints { make in
            make.top.leading.trailing.equalToSuperview()
            make.bottom.equalTo(view.safeAreaLayoutGuide.snp.top)
        }
        chromeHost.snp.makeConstraints { make in
            make.leading.trailing.equalToSuperview()
            chromeHeightConstraint = make.height.equalTo(BrowserTheme.chromeHeight).constraint
            chromeBottomConstraint = make.bottom.equalToSuperview().constraint
        }
        addressSuggestions.snp.makeConstraints { make in
            make.leading.trailing.equalToSuperview().inset(BrowserTheme.chromeCardInset + 8)
            make.bottom.equalTo(chromeHost.snp.top).offset(-8)
        }
        chromeCard.snp.makeConstraints { make in
            make.leading.trailing.equalToSuperview().inset(BrowserTheme.chromeCardInset)
            make.top.bottom.equalToSuperview()
        }
        chromeStack.snp.makeConstraints { make in
            make.edges.equalToSuperview().inset(UIEdgeInsets(top: 8, left: 8, bottom: 6, right: 8))
        }
        contentClipView.snp.makeConstraints { make in
            contentTopConstraint = make.top.equalTo(view.safeAreaLayoutGuide.snp.top).constraint
            make.leading.trailing.equalToSuperview()
            // Full-bleed to the physical bottom so the home-indicator band stays transparent.
            make.bottom.equalToSuperview()
        }
        contentContainer.snp.makeConstraints { make in
            make.edges.equalToSuperview()
        }
        adjacentTabPreview.snp.makeConstraints { make in
            make.edges.equalToSuperview()
        }
    }

    private func configureChromeBubble() {
        chromeBubble.isHidden = true
        chromeBubble.alpha = 0
        chromeBubble.onTap = { [weak self] in
            self?.setImmersiveBrowsing(false, animated: true)
        }
        chromeBubble.onDragEnded = { [weak self] center in
            self?.persistChromeBubbleCenter(center)
        }
        loadChromeBubbleCenterIfNeeded()
    }

    private func loadChromeBubbleCenterIfNeeded() {
        guard chromeBubbleCenter == nil else { return }
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.chromeBubbleCenterXKey) != nil,
           defaults.object(forKey: Self.chromeBubbleCenterYKey) != nil {
            chromeBubbleCenter = CGPoint(
                x: defaults.double(forKey: Self.chromeBubbleCenterXKey),
                y: defaults.double(forKey: Self.chromeBubbleCenterYKey)
            )
        }
    }

    private func persistChromeBubbleCenter(_ center: CGPoint) {
        chromeBubbleCenter = center
        let defaults = UserDefaults.standard
        defaults.set(center.x, forKey: Self.chromeBubbleCenterXKey)
        defaults.set(center.y, forKey: Self.chromeBubbleCenterYKey)
    }

    private func layoutChromeBubbleIfNeeded() {
        guard isImmersiveBrowsing, !chromeBubble.isHidden else { return }
        let size = CGSize(width: ChromeBubbleView.diameter, height: ChromeBubbleView.diameter)
        let raw = chromeBubbleCenter ?? ChromeBubbleView.defaultCenter(in: view)
        let center = ChromeBubbleView.clampedCenter(raw, in: view, size: size)
        chromeBubbleCenter = center
        chromeBubble.bounds = CGRect(origin: .zero, size: size)
        chromeBubble.center = center
        view.bringSubviewToFront(chromeBubble)
    }

    /// Fully hide address bar + toolbar; restore via the floating AssistiveTouch-style bubble.
    private func setImmersiveBrowsing(_ enabled: Bool, animated: Bool, announce: Bool = false) {
        if enabled {
            guard tabManager.selectedTab?.isNewTabPage != true else { return }
            guard !isBrowserChromeHiddenForHub else { return }
        }
        guard enabled != isImmersiveBrowsing else { return }
        isImmersiveBrowsing = enabled
        if enabled {
            isChromeCollapsed = false
            addressBar.endEditing(true)
            addressBar.hideCleanerMenu()
            // Always spawn at bottom-center when collapsing from the address-bar control.
            chromeBubbleCenter = nil
            let spaceColor = tabManager.selectedTab.flatMap { tab -> UIColor? in
                guard !tab.isIncognito, let container = tabManager.container(id: tab.containerID) else { return nil }
                return AccountColor.color(for: container)
            }
            chromeBubble.applyChromeTint(tabManager.selectedTab?.isIncognito == true ? BrowserTheme.privateAccent : spaceColor)
        }
        if animated {
            animateImmersiveBrowsingTransition(enabled: enabled)
        } else {
            applyImmersiveBrowsingChromeVisibility(enabled: enabled)
            remountWebLayoutAfterChromeChange()
        }
        setNeedsStatusBarAppearanceUpdate()
        if enabled, announce, !AppSettings.didShowImmersiveBrowsingTip {
            AppSettings.didShowImmersiveBrowsingTip = true
            Toast.show("Toolbar hidden — drag or tap the circle to restore".l10n, from: self)
        }
    }

    private func chromeBubbleMorphAnchor() -> CGPoint {
        if let button = addressBar.hideToolbarAnchorCenter(in: view) {
            return button
        }
        // Fallback: top-right of the chrome card (near the circle-dot control).
        let card = chromeHost.convert(chromeHost.bounds, to: view)
        return CGPoint(x: card.maxX - 28, y: card.minY + 22)
    }

    private func applyImmersiveBrowsingChromeVisibility(enabled: Bool) {
        let hideChrome = enabled || isBrowserChromeHiddenForHub
        chromeHost.layer.removeAllAnimations()
        chromeBubble.layer.removeAllAnimations()
        chromeHost.transform = .identity
        chromeHost.alpha = 1
        chromeHost.isHidden = hideChrome
        chromeHost.isUserInteractionEnabled = !hideChrome
        addressBar.isHidden = hideChrome
        chromeBubble.transform = .identity
        chromeBubble.isHidden = !enabled
        chromeBubble.alpha = enabled ? 1 : 0
        chromeBubble.isUserInteractionEnabled = enabled
        if enabled {
            layoutChromeBubbleIfNeeded()
            view.bringSubviewToFront(chromeBubble)
        }
        updateWebChromeContentInset()
        view.layoutIfNeeded()
    }

    private func remountWebLayoutAfterChromeChange() {
        tabManager.selectedTab?.webController?.webView?.setNeedsLayout()
        tabManager.selectedTab?.webController?.webView?.layoutIfNeeded()
    }

    /// Morph between the address-bar chrome and the AssistiveTouch bubble.
    private func animateImmersiveBrowsingTransition(enabled: Bool) {
        let size = CGSize(width: ChromeBubbleView.diameter, height: ChromeBubbleView.diameter)
        let anchor = chromeBubbleMorphAnchor()
        let bottomCenter = ChromeBubbleView.clampedCenter(
            ChromeBubbleView.defaultCenter(in: view),
            in: view,
            size: size
        )
        chromeHost.layer.removeAllAnimations()
        chromeBubble.layer.removeAllAnimations()
        chromeHost.isUserInteractionEnabled = false
        chromeBubble.isUserInteractionEnabled = false

        if enabled {
            chromeBubble.bounds = CGRect(origin: .zero, size: size)
            chromeBubble.center = anchor
            chromeBubble.transform = CGAffineTransform(scaleX: 0.28, y: 0.28)
            chromeBubble.alpha = 0.55
            chromeBubble.isHidden = false
            view.bringSubviewToFront(chromeBubble)

            chromeHost.isHidden = false
            addressBar.isHidden = false
            chromeHost.alpha = 1
            chromeHost.transform = .identity

            UIView.animate(
                withDuration: 0.42,
                delay: 0,
                usingSpringWithDamping: 0.82,
                initialSpringVelocity: 0.55,
                options: [.beginFromCurrentState, .allowUserInteraction]
            ) {
                self.chromeHost.alpha = 0
                self.chromeHost.transform = CGAffineTransform(translationX: 0, y: 18)
                    .scaledBy(x: 0.92, y: 0.92)
                self.chromeBubble.center = bottomCenter
                self.chromeBubble.transform = .identity
                self.chromeBubble.alpha = 1
                self.updateWebChromeContentInset()
                self.view.layoutIfNeeded()
            } completion: { finished in
                guard finished, self.isImmersiveBrowsing else { return }
                self.chromeBubbleCenter = bottomCenter
                self.chromeHost.isHidden = true
                self.addressBar.isHidden = true
                self.chromeHost.alpha = 1
                self.chromeHost.transform = .identity
                self.chromeBubble.isUserInteractionEnabled = true
                self.view.bringSubviewToFront(self.chromeBubble)
                self.remountWebLayoutAfterChromeChange()
            }
        } else {
            let start = chromeBubble.center
            chromeBubble.bounds = CGRect(origin: .zero, size: size)
            chromeBubble.center = start
            chromeBubble.transform = .identity
            chromeBubble.alpha = 1
            chromeBubble.isHidden = false
            view.bringSubviewToFront(chromeBubble)

            chromeHost.isHidden = false
            addressBar.isHidden = false
            chromeHost.alpha = 0
            chromeHost.transform = CGAffineTransform(translationX: 0, y: 22)
                .scaledBy(x: 0.94, y: 0.94)
            view.layoutIfNeeded()
            let endAnchor = chromeBubbleMorphAnchor()
            view.bringSubviewToFront(chromeBubble)

            UIView.animate(
                withDuration: 0.4,
                delay: 0,
                usingSpringWithDamping: 0.86,
                initialSpringVelocity: 0.45,
                options: [.beginFromCurrentState, .allowUserInteraction]
            ) {
                self.chromeBubble.center = endAnchor
                self.chromeBubble.transform = CGAffineTransform(scaleX: 0.28, y: 0.28)
                self.chromeBubble.alpha = 0
                self.chromeHost.alpha = 1
                self.chromeHost.transform = .identity
                self.updateWebChromeContentInset()
                self.view.layoutIfNeeded()
            } completion: { finished in
                guard finished, !self.isImmersiveBrowsing else { return }
                self.chromeBubble.isHidden = true
                self.chromeBubble.alpha = 0
                self.chromeBubble.transform = .identity
                self.chromeHost.isUserInteractionEnabled = true
                self.view.bringSubviewToFront(self.chromeHost)
                self.remountWebLayoutAfterChromeChange()
            }
        }
    }

    /// Scroll-down: shrink address into a bottom domain pill and hide the toolbar.
    /// Scroll-up / tap pill: restore the full chrome card.
    private func setChromeCollapsed(_ collapsed: Bool, animated: Bool) {
        if collapsed {
            guard tabManager.selectedTab?.isNewTabPage != true else { return }
            guard !isBrowserChromeHiddenForHub, !isImmersiveBrowsing else { return }
            guard !addressBar.isHidden else { return }
            // Don't collapse chrome while the keyboard is up — address field would stay covered.
            guard keyboardOverlap < 1 else { return }
            // Cleaner mode stays in the capsule chrome — never dismiss it on collapse.
            if tabManager.selectedTab?.webController?.isPageCleanerActive != true {
                addressBar.hideCleanerMenu()
            }
        }
        guard !isBrowserChromeHiddenForHub, !isImmersiveBrowsing else { return }
        guard collapsed != isChromeCollapsed else { return }

        let heightBefore = tabManager.selectedTab?.webController?.webView?.bounds.height ?? 0

        isChromeCollapsed = collapsed
        isAdjustingChromeLayout = true
        applyCompactChromeLayout(collapsed)
        updateChromeBottomOffset(animated: false)

        let animations = {
            self.view.layoutIfNeeded()
            self.compensateWebScrollForChromeHeightChange(heightBefore: heightBefore)
        }
        let finish = {
            // Defer clearing so any same-turn scroll KVO still sees the suppress flag.
            DispatchQueue.main.async {
                self.isAdjustingChromeLayout = false
                self.scrollAccumulator = 0
            }
        }
        if animated {
            UIView.animate(
                withDuration: 0.28,
                delay: 0,
                options: [.curveEaseInOut, .beginFromCurrentState, .allowUserInteraction],
                animations: animations,
                completion: { _ in finish() }
            )
        } else {
            animations()
            finish()
        }
        // Border progress lives on the address pill in both expanded and compact chrome.
        addressBar.setProgress(pageLoadProgress, isLoading: isPageLoading && !isImmersiveBrowsing)
        updateWebChromeContentInset()
        setNeedsStatusBarAppearanceUpdate()
    }

    private func applyCompactChromeLayout(_ compact: Bool) {
        let host = Self.compactHostDisplay(
            for: tabManager.selectedTab?.url ?? tabManager.selectedTab?.webController?.webView?.url
        )
        let cleanerOn = tabManager.selectedTab?.webController?.isPageCleanerActive == true
            || addressBar.cleanerMenuExtraHeight > 0
        let cleanerExtra = addressBar.cleanerMenuExtraHeight
        let pillWidth = compactChromeWidth(for: host)
        // Cleaner mode keeps the capsule pill, with the chip bar above it (full-width host).
        addressBar.setCompact(compact, host: host, pillWidth: (compact && cleanerOn) ? pillWidth : nil)
        toolbar.isHidden = compact
        toolbar.alpha = compact ? 0 : 1

        let cleanerCapsule = compact && cleanerOn
        chromeCard.backgroundColor = compact
            ? .clear
            : chromeCardFillColor()
        chromeCard.layer.cornerRadius = compact ? 0 : 28
        // Allow the compact pill / cleaner chips to draw outside the card.
        chromeCard.clipsToBounds = !compact

        chromeCard.snp.remakeConstraints { make in
            make.top.bottom.equalToSuperview()
            if compact && !cleanerCapsule {
                make.centerX.equalToSuperview()
                make.width.equalTo(pillWidth)
            } else {
                make.leading.trailing.equalToSuperview().inset(BrowserTheme.chromeCardInset)
            }
        }
        chromeStack.snp.remakeConstraints { make in
            if compact {
                // Host stays 48pt so the pill has room around it; the 36pt bar is centered.
                make.leading.trailing.centerY.equalToSuperview()
            } else {
                make.edges.equalToSuperview().inset(UIEdgeInsets(top: 8, left: 8, bottom: 6, right: 8))
            }
        }
        chromeHeightConstraint?.update(
            offset: (compact ? BrowserTheme.chromeCompactHeight : BrowserTheme.chromeHeight) + cleanerExtra
        )
        addressBar.snp.updateConstraints { make in
            make.height.equalTo(
                (compact ? BrowserTheme.chromeCompactPillHeight : BrowserTheme.addressBarHeight) + cleanerExtra
            )
        }
        if compact {
            view.bringSubviewToFront(chromeHost)
        }
    }

    /// Menu / tools entry: select This site, hide address chrome, float the Web Editor bar.
    private func enterWebCleanerMode() {
        guard let web = tabManager.selectedTab?.webController else {
            Toast.show("No page to clean", from: self)
            return
        }
        web.enterPageCleaner(urlOnly: false)
        guard web.isPageCleanerActive else { return }
        addressBar.enterCleanerMode(urlOnly: false)
        applyWebEditorChromeHidden(true, animated: true)
    }

    /// Hide bottom chrome while Web Editor floats over the page.
    private func applyWebEditorChromeHidden(_ hidden: Bool, animated: Bool) {
        let updates = {
            if hidden {
                self.chromeHost.isHidden = true
                self.chromeHost.isUserInteractionEnabled = false
                self.chromeHost.alpha = 0
                self.toolbar.isHidden = true
                self.toolbar.alpha = 0
            } else if !self.isImmersiveBrowsing && !self.isBrowserChromeHiddenForHub {
                self.chromeHost.isHidden = false
                self.chromeHost.isUserInteractionEnabled = true
                self.chromeHost.alpha = 1
                self.toolbar.isHidden = self.isChromeCollapsed
                self.toolbar.alpha = self.isChromeCollapsed ? 0 : 1
                self.view.bringSubviewToFront(self.chromeHost)
            }
            self.updateWebChromeContentInset()
        }
        if animated {
            UIView.animate(withDuration: 0.22, animations: updates)
        } else {
            updates()
        }
        if hidden {
            addressBar.bringCleanerFloatingBarToFront()
            addressBar.relayoutCleanerFloatingBarIfNeeded()
        }
    }

    private func compactChromeWidth(for host: String) -> CGFloat {
        let font = UIFont.systemFont(ofSize: 15, weight: .medium)
        let textW = ceil((host as NSString).size(withAttributes: [.font: font]).width)
        let width = textW + 64
        let maxW = max(view.bounds.width - 72, 160)
        return min(max(width, 148), maxW)
    }

    private static func compactHostDisplay(for url: URL?) -> String {
        guard let host = url?.host, !host.isEmpty else { return "Search".l10n }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    /// When bottom chrome shows, the web view shrinks from the bottom. Without adjusting
    /// `contentOffset`, the last screenful of the page stays behind the address bar.
    private func compensateWebScrollForChromeHeightChange(heightBefore: CGFloat) {
        guard let webView = tabManager.selectedTab?.webController?.webView,
              heightBefore > 1 else { return }
        let heightAfter = webView.bounds.height
        let delta = heightBefore - heightAfter
        // Only when chrome expands (webview shrinks). Collapsing during a scroll gesture
        // already reveals more content; adjusting there fights the user's finger.
        guard delta > 0.5 else { return }

        let scrollView = webView.scrollView
        let inset = scrollView.adjustedContentInset
        let minY = -inset.top
        let maxY = max(
            minY,
            scrollView.contentSize.height - scrollView.bounds.height + inset.bottom
        )
        var offset = scrollView.contentOffset
        let nextY = min(max(offset.y + delta, minY), maxY)
        guard abs(nextY - offset.y) > 0.5 else { return }
        offset.y = nextY
        // Setting contentOffset while the user is still dragging re-enters didScroll and
        // would flip chrome hide↔show forever — keep isAdjustingChromeLayout set by caller.
        scrollView.contentOffset = offset
    }

    /// Places chrome above the home indicator, or above the keyboard when it overlaps.
    /// When compact, the domain pill sits near the physical bottom of the screen.
    private func updateChromeBottomOffset(animated: Bool) {
        guard !isBrowserChromeHiddenForHub else { return }
        let safeBottom = effectiveSafeBottom()
        let offset: CGFloat
        if keyboardOverlap > 0 {
            // Distance from the physical bottom, so the bar clears the keyboard.
            offset = -keyboardOverlap
        } else if isChromeCollapsed {
            // Pill floats just above the physical bottom, inside the home-indicator band.
            offset = -10
        } else {
            offset = -safeBottom
        }
        chromeBottomConstraint?.update(offset: offset)

        guard animated else { return }
        UIView.animate(
            withDuration: 0.25,
            delay: 0,
            options: [.curveEaseInOut, .beginFromCurrentState, .allowUserInteraction],
            animations: { self.view.layoutIfNeeded() }
        )
    }

    @objc private func keyboardWillChange(_ notification: Notification) {
        // Resume from another app delivers a stale keyboard frame and lifts the address bar.
        guard UIApplication.shared.applicationState == .active else { return }
        guard browserHasActiveTextInput() else {
            if keyboardOverlap > 0 {
                keyboardOverlap = 0
                updateChromeBottomOffset(animated: false)
            }
            return
        }
        guard let frame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
        let converted = view.convert(frame, from: nil)
        let overlap = max(0, view.bounds.maxY - converted.minY)
        // Ignore tiny changes / floating keyboard fully off the bottom.
        keyboardOverlap = overlap > 20 ? overlap : 0
        if keyboardOverlap > 0 {
            isChromeCollapsed = false
            statusBarFill.alpha = 1
            contentTopConstraint?.deactivate()
            contentClipView.snp.prepareConstraints { make in
                contentTopConstraint = make.top.equalTo(view.safeAreaLayoutGuide.snp.top).constraint
            }
            contentTopConstraint?.activate()
        }
        animateChromeWithKeyboard(notification)
    }

    @objc private func keyboardWillHide(_ notification: Notification) {
        keyboardOverlap = 0
        animateChromeWithKeyboard(notification)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.tabManager.selectedTab?.webController?.repairBilibiliStickyPlayerIfNeeded()
        }
    }

    private func animateChromeWithKeyboard(_ notification: Notification) {
        let duration = (notification.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? NSNumber)?.doubleValue ?? 0.25
        let curveRaw = (notification.userInfo?[UIResponder.keyboardAnimationCurveUserInfoKey] as? NSNumber)?.uintValue
            ?? UIView.AnimationOptions.curveEaseInOut.rawValue
        let options = UIView.AnimationOptions(rawValue: curveRaw << 16).union(.beginFromCurrentState)
        let heightBefore = tabManager.selectedTab?.webController?.webView?.bounds.height ?? 0
        isAdjustingChromeLayout = true
        updateChromeBottomOffset(animated: false)
        UIView.animate(withDuration: duration, delay: 0, options: options, animations: {
            self.view.layoutIfNeeded()
            self.compensateWebScrollForChromeHeightChange(heightBefore: heightBefore)
        }, completion: { _ in
            DispatchQueue.main.async {
                self.isAdjustingChromeLayout = false
                self.scrollAccumulator = 0
            }
        })
    }

    override var preferredStatusBarStyle: UIStatusBarStyle {
        // Space home wallpaper bleeds under the status bar; prefer light icons over photos.
        if isShowingSpaceHome, HomeWallpaper.selected != .default {
            return .lightContent
        }
        return .default
    }

    /// Non-private Space home (Account Hub) — wallpaper should edge-to-edge under the status bar.
    private var isShowingSpaceHome: Bool {
        guard let tab = tabManager.selectedTab else { return false }
        return tab.isNewTabPage && !tab.isIncognito
    }

    private func applyLoadingProgress(_ progress: Double, isLoading: Bool) {
        // WKWebView often keeps isLoading=true after estimatedProgress hits 1.0;
        // never keep the bar visible once progress is complete.
        let activelyLoading = isLoading && progress < 1
        isPageLoading = activelyLoading
        pageLoadProgress = progress
        let showOnAddressBar = activelyLoading
            && !isImmersiveBrowsing
            && !(tabManager.selectedTab?.isNewTabPage ?? true)
        addressBar.setProgress(progress, isLoading: showOnAddressBar)
    }

    private func resetChromeForCurrentTab() {
        scrollAccumulator = 0
        if isImmersiveBrowsing {
            setImmersiveBrowsing(false, animated: false)
        }
        setChromeCollapsed(false, animated: false)
        applyLoadingProgress(0, isLoading: false)
    }

    /// Hides address bar + toolbar for Space Hub; restores them for web / private NTP.
    private func setBrowserChromeHiddenForHub(_ hidden: Bool) {
        guard hidden != isBrowserChromeHiddenForHub else { return }
        if hidden, isImmersiveBrowsing {
            setImmersiveBrowsing(false, animated: false)
        }
        isBrowserChromeHiddenForHub = hidden
        chromeHost.isHidden = hidden || isImmersiveBrowsing
        chromeHost.isUserInteractionEnabled = !(hidden || isImmersiveBrowsing)
        addressBar.isHidden = hidden || isImmersiveBrowsing
        if !hidden {
            isChromeCollapsed = false
            updateChromeBottomOffset(animated: false)
        }
        updateHomeFullBleedLayout()
        updateWebChromeContentInset()
        view.layoutIfNeeded()
        setNeedsStatusBarAppearanceUpdate()
    }

    /// Pin Space home under the status bar so wallpaper is truly full-screen at the top.
    private func updateHomeFullBleedLayout() {
        let fullBleed = isShowingSpaceHome
        statusBarFill.isHidden = fullBleed
        if !fullBleed {
            statusBarFill.alpha = 1
            statusBarFill.backgroundColor = view.backgroundColor
        }
        contentClipView.snp.remakeConstraints { make in
            if fullBleed {
                contentTopConstraint = make.top.equalToSuperview().constraint
            } else {
                contentTopConstraint = make.top.equalTo(view.safeAreaLayoutGuide.snp.top).constraint
            }
            make.leading.trailing.equalToSuperview()
            make.bottom.equalToSuperview()
        }
    }

    /// Keep page content scrollable above the floating chrome; page paints through the home-indicator band.
    private func updateWebChromeContentInset() {
        let safeBottom = effectiveSafeBottom()
        let chromeBottom: CGFloat
        if isBrowserChromeHiddenForHub || isImmersiveBrowsing || chromeHost.isHidden {
            chromeBottom = 0
        } else if isChromeCollapsed {
            // Pill floats in/near the home-indicator band — don't double-count safe area.
            chromeBottom = BrowserTheme.chromeCompactHeight
        } else {
            chromeBottom = BrowserTheme.chromeHeight
        }
        // WebView reaches the physical bottom; expanded chrome also clears the home indicator.
        let bottom = isChromeCollapsed ? chromeBottom : (chromeBottom + safeBottom)
        for tab in tabManager.tabs {
            guard let scrollView = tab.webController?.webView?.scrollView else { continue }
            var inset = scrollView.contentInset
            var indicator = scrollView.verticalScrollIndicatorInsets
            guard abs(inset.bottom - bottom) > 0.5 || abs(indicator.bottom - bottom) > 0.5 else { continue }
            inset.bottom = bottom
            indicator.bottom = bottom
            scrollView.contentInset = inset
            scrollView.verticalScrollIndicatorInsets = indicator
        }
        // Account hub content sits above the floating chrome (system safe area already
        // excludes the home indicator).
        accountHubController?.additionalSafeAreaInsets.bottom =
            (isBrowserChromeHiddenForHub || isImmersiveBrowsing || chromeHost.isHidden) ? 0 : BrowserTheme.chromeHeight
    }

    private func showSelectedTab() {
        guard let tab = tabManager.selectedTab else { return }
        dismissBackHistoryMenu()
        // Pause inline media on the tab we're leaving (PiP / YouTube Music keep-alive are skipped).
        if let currentWeb = currentContent as? WebViewController,
           let outgoing = tabManager.tabs.first(where: { $0.webController === currentWeb }),
           outgoing.id != tab.id {
            let outgoingWeb = currentWeb
            MediaPlaybackSupport.pauseMediaIfNeeded(in: outgoingWeb.webView, owner: outgoingWeb)
            // Beat visibility keep-alive that may race when the WKWebView is detached.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                MediaPlaybackSupport.pauseMediaIfNeeded(in: outgoingWeb.webView, owner: outgoingWeb)
            }
        }
        // Keep a preview of the tab we're leaving so the switcher isn't blank.
        if AppSettings.showTabsPreviewImages,
           let currentWeb = currentContent as? WebViewController,
           let outgoing = tabManager.tabs.first(where: { $0.webController === currentWeb }),
           outgoing.id != tab.id,
           !outgoing.isNewTabPage {
            captureSnapshot(for: outgoing, completion: nil)
        }
        // Drop synthetic Forward→page if the user switched to some other real tab.
        if let returnID = chromeReturnTabID, !tab.isNewTabPage, tab.id != returnID {
            chromeReturnTabID = nil
        }
        applyPrivateChrome(tab.isIncognito)
        resetChromeForCurrentTab()
        refreshAccountChip()
        if tab.isNewTabPage {
            if tab.isIncognito {
                showPrivateNewTab()
            } else {
                showNewTab(for: tab)
            }
            // NTP has no WebView; still reclaim others under the global/account caps.
            tabManager.evictExcessWebViews(protecting: tab)
        } else {
            showWeb(for: tab)
        }
        refreshToolbar()
        updateWebChromeContentInset()
    }

    private func refreshAccountChip() {
        guard let tab = tabManager.selectedTab else {
            toolbar.setAccount(name: "", color: .clear, visible: false)
            applyPrivateChrome(false)
            return
        }
        if tab.isIncognito {
            toolbar.setAccount(name: "", color: .clear, visible: false)
            applyPrivateChrome(true)
            return
        }
        let container = tabManager.container(id: tab.containerID) ?? tabManager.defaultContainer
        toolbar.setAccount(
            name: container.name,
            color: AccountColor.color(for: container),
            visible: true
        )
        applyPrivateChrome(false)
    }

    /// Switch space and show a strong, hard-to-miss identity change.
    private func switchToAccountWithFeedback(_ id: UUID, subtitle: String? = nil) {
        guard let container = tabManager.container(id: id) else { return }
        if SpaceLockStore.requiresUnlock(id) {
            presentSpaceUnlock(for: id) { [weak self] success in
                guard success else { return }
                self?.switchToAccountWithFeedback(id, subtitle: subtitle)
            }
            return
        }
        if let previous = tabManager.selectedTab.flatMap({ $0.isIncognito ? nil : $0.containerID }),
           previous != id {
            SpaceLockStore.revokeUnlock(previous)
        }
        _ = tabManager.switchToAccount(id)
        showSelectedTab()
        refreshAccountChip()
        toolbar.pulseAccountChip()
        AppAnalytics.logSpaceSwitch(
            spaceName: container.name,
            source: "chip",
            spaceCount: tabManager.sortedContainers.count
        )
        AppReviewPrompt.recordSpaceSwitch()
        let color = AccountColor.color(for: container)
        let detail = subtitle
            ?? "Cookies, history, bookmarks & home stay with this space"
        presentAccountSwitchBanner(name: container.name, detail: detail, color: color)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        flashChrome(with: color)
        AppReviewPrompt.maybeRequest(
            from: self,
            trigger: "space_switch",
            spaceCount: tabManager.sortedContainers.count
        )
    }

    private var spaceLockSetupBridge: SpaceLockSetupBridge?

    private func presentSpaceUnlock(for containerID: UUID, completion: @escaping (Bool) -> Void) {
        let setup = AppLockSetupViewController(mode: .verifySpace(containerID: containerID, action: .unlockSession))
        let bridge = SpaceLockSetupBridge { [weak self] success in
            self?.spaceLockSetupBridge = nil
            completion(success)
        }
        spaceLockSetupBridge = bridge
        setup.delegate = bridge
        present(setup, animated: true)
    }

    private func presentAccountSwitchBanner(name: String, detail: String, color: UIColor) {
        view.subviews.filter { $0.tag == 9_401_122 }.forEach { $0.removeFromSuperview() }

        let banner = UIView()
        banner.tag = 9_401_122
        banner.backgroundColor = BrowserTheme.elevated
        banner.layer.cornerRadius = 14
        banner.layer.borderWidth = 1.5
        banner.layer.borderColor = color.cgColor
        banner.clipsToBounds = true
        banner.alpha = 0
        banner.transform = CGAffineTransform(translationX: 0, y: -12)

        let dot = UIView()
        dot.backgroundColor = color
        dot.layer.cornerRadius = 5

        let title = UILabel()
        title.text = "Now browsing as \(name)"
        title.font = .systemFont(ofSize: 16, weight: .semibold)
        title.textColor = BrowserTheme.textPrimary
        title.numberOfLines = 1

        let body = UILabel()
        body.text = detail
        body.font = .systemFont(ofSize: 13)
        body.textColor = BrowserTheme.textSecondary
        body.numberOfLines = 2

        let textStack = UIStackView(arrangedSubviews: [title, body])
        textStack.axis = .vertical
        textStack.spacing = 2

        let row = UIStackView(arrangedSubviews: [dot, textStack])
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = 10
        banner.addSubview(row)
        view.addSubview(banner)

        dot.snp.makeConstraints { $0.size.equalTo(10) }
        row.snp.makeConstraints { make in
            make.edges.equalToSuperview().inset(UIEdgeInsets(top: 12, left: 14, bottom: 12, right: 14))
        }
        banner.snp.makeConstraints { make in
            make.top.equalTo(view.safeAreaLayoutGuide).offset(10)
            make.leading.trailing.equalToSuperview().inset(16)
        }

        UIView.animate(withDuration: 0.28, delay: 0, options: .curveEaseOut) {
            banner.alpha = 1
            banner.transform = .identity
        }
        UIView.animate(withDuration: 0.35, delay: 2.2, options: .curveEaseIn) {
            banner.alpha = 0
            banner.transform = CGAffineTransform(translationX: 0, y: -8)
        } completion: { _ in
            banner.removeFromSuperview()
        }
    }

    private func flashChrome(with color: UIColor) {
        let flash = UIView()
        flash.backgroundColor = color.withAlphaComponent(0.2)
        flash.isUserInteractionEnabled = false
        flash.alpha = 0
        view.addSubview(flash)
        flash.snp.makeConstraints { $0.edges.equalToSuperview() }
        UIView.animate(withDuration: 0.15, animations: {
            flash.alpha = 1
        }, completion: { _ in
            UIView.animate(withDuration: 0.45, animations: {
                flash.alpha = 0
            }, completion: { _ in
                flash.removeFromSuperview()
            })
        })
    }

    private func presentAccountHub() {
        setChromeCollapsed(false, animated: false)
        view.layoutIfNeeded()

        let previewID = tabManager.selectedTab.flatMap { $0.isIncognito ? nil : $0.containerID }
            ?? tabManager.defaultContainer.id
        let hub = AccountHubViewController(
            tabManager: tabManager,
            previewAccountID: previewID,
            isOverlay: true
        )
        hub.delegate = self
        hub.modalPresentationStyle = .overFullScreen
        hub.modalTransitionStyle = .coverVertical
        present(hub, animated: true) { [weak self] in
            guard let self else { return }
            if self.tabManager.selectedTab?.webController?.isPictureInPictureActive != true {
                MediaPlaybackSupport.resumeMediaIfNeeded(in: self.tabManager.selectedTab?.webController?.webView)
            }
        }
    }

    private func presentAccountSwitcher() {
        presentAccountHub()
    }

    private func presentAccountManager(from presenter: UIViewController? = nil) {
        let vc = ContainerManageViewController(tabManager: tabManager)
        vc.delegate = self
        let nav = UINavigationController(rootViewController: vc)
        nav.overrideUserInterfaceStyle = BrowserTheme.preferredUserInterfaceStyle
        BrowserTheme.applyNavigationBar(to: nav.navigationBar)
        // Prefer the requester (e.g. overlay Space Hub) so we don't fail when BVC
        // is already presenting another modal.
        let host = presenter
            ?? presentedViewController
            ?? self
        host.present(nav, animated: true)
    }

    private func presentAddAccount() {
        PremiumCoordinator.ensureCanCreateSpace(
            from: self,
            currentCount: tabManager.containers.count
        ) { [weak self] in
            guard let self else { return }
            let edit = ContainerEditViewController(
                container: nil,
                tabManager: self.tabManager,
                suggestedPresetIndex: self.tabManager.containers.count
            )
            edit.delegate = self
            let nav = UINavigationController(rootViewController: edit)
            nav.overrideUserInterfaceStyle = BrowserTheme.preferredUserInterfaceStyle
            BrowserTheme.applyNavigationBar(to: nav.navigationBar)
            self.present(nav, animated: true)
        }
    }

    /// Accent for the Space on screen. Private tabs use the private accent.
    func currentSpaceAccentColor() -> UIColor {
        guard let tab = tabManager.selectedTab, !tab.isIncognito else {
            if tabManager.selectedTab?.isIncognito == true {
                return BrowserTheme.privateAccent
            }
            return AccountColor.color(for: tabManager.defaultContainer)
        }
        let container = tabManager.container(id: tab.containerID) ?? tabManager.defaultContainer
        return AccountColor.color(for: container)
    }

    private func applyPrivateChrome(_ isPrivate: Bool) {
        let spaceColor: UIColor? = {
            guard !isPrivate,
                  let tab = tabManager.selectedTab,
                  !tab.isIncognito else { return nil }
            let container = tabManager.container(id: tab.containerID) ?? tabManager.defaultContainer
            return AccountColor.color(for: container)
        }()
        let onHome = !isPrivate && tabManager.selectedTab?.isNewTabPage == true
        let bg = isPrivate
            ? BrowserTheme.privateBackground
            : (onHome
                ? BrowserTheme.spaceHomeColor(spaceColor: spaceColor)
                : BrowserTheme.spaceSurfaceColor(spaceColor: spaceColor))
        view.backgroundColor = bg
        contentClipView.backgroundColor = bg
        contentContainer.backgroundColor = onHome ? .clear : bg
        chromeHost.backgroundColor = .clear
        // Shared floating card (same on home and web). Home-indicator band stays clear of this fill.
        if !isChromeCollapsed {
            chromeCard.backgroundColor = chromeCardFillColor(isPrivate: isPrivate, spaceColor: spaceColor)
        }
        addressBar.setPrivateMode(isPrivate)
        toolbar.setPrivateMode(isPrivate)
        if isPrivate {
            addressBar.setSpaceChrome(nil)
            toolbar.setSpaceChrome(nil)
        } else {
            addressBar.setSpaceChrome(spaceColor)
            toolbar.setSpaceChrome(spaceColor)
        }
        accountHubController?.applySpaceChrome(spaceColor: spaceColor)
        updateHomeFullBleedLayout()
        setNeedsStatusBarAppearanceUpdate()
    }

    /// Floating address+toolbar card fill — Space accent when not Private.
    private func chromeCardFillColor(
        isPrivate: Bool? = nil,
        spaceColor: UIColor? = nil
    ) -> UIColor {
        let priv = isPrivate ?? (tabManager.selectedTab?.isIncognito == true)
        if priv { return BrowserTheme.privateElevated }
        let tint = spaceColor ?? {
            guard let tab = tabManager.selectedTab, !tab.isIncognito else { return nil }
            let container = tabManager.container(id: tab.containerID) ?? tabManager.defaultContainer
            return AccountColor.color(for: container)
        }()
        return BrowserTheme.spaceElevatedColor(spaceColor: tint)
    }

    private func showNewTab(for tab: BrowserTab) {
        // Keep address bar + toolbar visible so home matches the simple Favorites layout.
        setBrowserChromeHiddenForHub(false)
        let hub: AccountHubViewController
        if let existing = accountHubController {
            hub = existing
            hub.updatePreviewAccount(tab.containerID)
        } else {
            hub = AccountHubViewController(
                tabManager: tabManager,
                previewAccountID: tab.containerID,
                isOverlay: false
            )
            hub.delegate = self
            accountHubController = hub
        }
        embed(hub)
        addressBar.setURLText("")
        addressBar.setProgress(0, isLoading: false)
        refreshToolbar()
    }

    private func showPrivateNewTab() {
        setBrowserChromeHiddenForHub(false)
        let ntp: PrivateNewTabViewController
        if let existing = privateNewTabController {
            ntp = existing
        } else {
            ntp = PrivateNewTabViewController()
            ntp.delegate = self
            privateNewTabController = ntp
        }
        embed(ntp)
        addressBar.setURLText("")
        addressBar.setProgress(0, isLoading: false)
    }

    private func makeWebController(for tab: BrowserTab) -> WebViewController {
        if tab.isIncognito {
            return WebViewController(
                isIncognito: true,
                geoConfiguration: .fromAppSettings(),
                tabUserAgentSettings: tab.userAgentSettings
            )
        }
        let container = tabManager.container(id: tab.containerID) ?? tabManager.defaultContainer
        return WebViewController(
            isIncognito: false,
            websiteDataStore: TabSessionStore.dataStore(for: tabManager.sessionID(for: tab)),
            geoConfiguration: .from(container: container),
            identityProfile: container.identity,
            tabUserAgentSettings: tab.userAgentSettings,
            containerID: container.id
        )
    }

    private func embed(_ child: UIViewController) {
        if currentContent === child, child.view.superview === contentContainer { return }
        if currentContent === child {
            contentContainer.addSubview(child.view)
            child.view.snp.remakeConstraints { make in make.edges.equalToSuperview() }
            return
        }
        if let current = currentContent {
            current.willMove(toParent: nil)
            current.view.removeFromSuperview()
            current.removeFromParent()
        }
        addChild(child)
        contentContainer.addSubview(child.view)
        child.view.snp.makeConstraints { make in make.edges.equalToSuperview() }
        child.didMove(toParent: self)
        currentContent = child
    }

    /// Lets Split View take ownership of a tab's live WebView without destroying its session.
    func detachEmbeddedIfNeeded(_ child: UIViewController) {
        if currentContent === child {
            currentContent = nil
        }
        guard child.parent === self else { return }
        child.willMove(toParent: nil)
        child.view.removeFromSuperview()
        child.removeFromParent()
    }

    private func navigate(to url: URL, in tab: BrowserTab? = nil) {
        guard let tab = tab ?? tabManager.selectedTab else { return }
        chromeReturnTabID = nil
        tab.isNewTabPage = false
        tab.url = url
        tab.title = url.host ?? "Untitled"
        tab.lastAccessed = Date()
        setBrowserChromeHiddenForHub(false)
        addressBar.setURLText(Self.addressBarDisplayText(for: url))

        let web: WebViewController
        if let existing = tab.webController {
            web = existing
            configureWebController(web, for: tab)
        } else {
            web = makeWebController(for: tab)
            configureWebController(web, for: tab)
            tab.webController = web
        }
        embed(web)
        web.load(url: url)
        tabManager.evictExcessWebViews(protecting: tab)
        refreshToolbar()
        accountHubController?.reloadFromExternalChange()
        tabManager.persistSessionIfNeeded()
    }

    /// Opens a user-chosen URL without closing sibling webpage tabs.
    /// Same exact URL in this Space / mode reuses that tab; different URLs (including same host) get their own tab.
    private func openWebpageClosingPreviousTabs(_ url: URL) {
        let selected = tabManager.selectedTab
        let incognito = selected?.isIncognito ?? false
        let containerID = selected.flatMap { $0.isIncognito ? nil : Optional($0.containerID) }

        chromeReturnTabID = nil

        if let existing = existingWebpageTab(matching: url, incognito: incognito, containerID: containerID) {
            if tabManager.selectedTab?.id != existing.id {
                tabManager.selectTab(id: existing.id)
                showSelectedTab()
            } else {
                navigate(to: url, in: existing)
            }
            return
        }

        if let selected, selected.isNewTabPage {
            navigate(to: url, in: selected)
            return
        }

        openURLInNewTab(
            url,
            incognito: incognito,
            inheritContainerFrom: selected,
            containerID: containerID
        )
    }

    /// Match webpage tabs by normalized URL so `x.com/a` and `x.com/b` stay separate tabs.
    /// Exact-URL reuse is always scoped to one Space (or Private); other Spaces keep their own copy.
    private func existingWebpageTab(
        matching url: URL,
        incognito: Bool,
        containerID: UUID?
    ) -> BrowserTab? {
        let target = Self.normalizedTabURLKey(url)
        return tabManager.tabs.first { tab in
            guard tab.isIncognito == incognito, !tab.isNewTabPage else { return false }
            if !incognito {
                // Never match across Spaces — same URL may exist in Personal and Work together.
                guard let containerID, tab.containerID == containerID else { return false }
            }
            guard let tabURL = tab.url ?? tab.webController?.webView?.url else { return false }
            return Self.normalizedTabURLKey(tabURL) == target
        }
    }

    private static func normalizedTabURLKey(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString.lowercased()
        }
        components.fragment = nil
        if let host = components.host {
            components.host = host.lowercased()
        }
        if components.path.count > 1, components.path.hasSuffix("/") {
            components.path.removeLast()
        }
        return (components.string ?? url.absoluteString).lowercased()
    }

    /// Full page URL for the address bar (empty for about: pages / missing URL).
    private static func addressBarDisplayText(for url: URL?) -> String {
        guard let url else { return "" }
        let text = url.absoluteString
        if text.hasPrefix("about:") { return "" }
        return text
    }

    /// Opens `url` in a new tab in the given / parent / currently selected container session.
    private func openURLInNewTab(
        _ url: URL,
        incognito: Bool = false,
        inheritContainerFrom parent: BrowserTab? = nil,
        containerID: UUID? = nil
    ) {
        let resolvedContainerID: UUID? = {
            guard !incognito else { return nil }
            if let containerID { return containerID }
            if let parent, !parent.isIncognito { return parent.containerID }
            if let selected = tabManager.selectedTab, !selected.isIncognito {
                return selected.containerID
            }
            return nil
        }()
        let parentForUA = parent
            ?? (incognito ? tabManager.selectedTab.flatMap { $0.isIncognito ? $0 : nil } : nil)
        let tab = tabManager.addTab(
            incognito: incognito,
            select: true,
            containerID: resolvedContainerID,
            inheritUserAgentFrom: parentForUA
        )
        XSiteProbe.log("browser.openURLInNewTab", [
            "url": url.absoluteString,
            "incognito": incognito,
            "tabID": tab.id.uuidString
        ])
        navigate(to: url, in: tab)
    }

    func refreshToolbar() {
        let tab = tabManager.selectedTab
        let web = tab?.webController
        let isPrivate = tab?.isIncognito ?? false
        let isNTP = tab?.isNewTabPage == true
        let webCanGoBack = web?.canGoBack ?? false
        let webCanGoForward = web?.canGoForward ?? false
        // After Home (or Back→Home), Back restores the remembered webpage tab.
        let hasHomeReturn: Bool = {
            guard isNTP, let id = chromeReturnTabID else { return false }
            return tabManager.tabs.contains(where: { $0.id == id })
        }()
        let canGoBack = webCanGoBack || hasHomeReturn
        // Keep Forward for in-page history only so the Home icon stays available on NTP.
        let canGoForward = webCanGoForward
        // Back works for web history, home-return, or leaving a page for Home when history is empty.
        let backActionable = canGoBack || (!isNTP && tab?.url != nil)
        toolbar.update(
            canGoBack: canGoBack,
            canGoForward: canGoForward,
            tabCount: tabManager.toolbarTabCount(incognito: isPrivate),
            isPrivate: isPrivate,
            backActionable: backActionable
        )
        addressBar.updateNavigation(
            canGoBack: webCanGoBack,
            canGoForward: webCanGoForward,
            visible: false
        )
        addressBar.setPageCleanerActive(tabManager.selectedTab?.webController?.isPageCleanerActive == true)
        maybeShowAddressBarSwipeTip()
    }

    /// Opens / selects the Home (NTP) tab without clearing a pending Forward→page return.
    private func openHomeTabPreservingReturn() {
        if tabManager.selectedTab?.isNewTabPage == true, tabManager.selectedTab?.isIncognito != true {
            refreshToolbar()
            return
        }
        let containerID = tabManager.selectedTab.flatMap { $0.isIncognito ? nil : $0.containerID }
        if let existing = tabManager.tabs.first(where: {
            !$0.isIncognito && $0.isNewTabPage && $0.containerID == containerID
        }) {
            tabManager.selectTab(id: existing.id)
        } else {
            _ = tabManager.addTab(incognito: false, select: true, containerID: containerID)
        }
        showSelectedTab()
    }

    private weak var addressBarSwipeTip: AddressBarSwipeTipView?

    private func maybeShowAddressBarSwipeTip() {
        guard addressBarSwipeTip == nil else { return }
        guard !AppSettings.didShowAddressBarSwipeTip else { return }
        guard presentedViewController == nil else { return }
        guard !addressBar.isHidden, addressBar.window != nil else { return }
        let isPrivate = tabManager.selectedTab?.isIncognito ?? false
        guard tabManager.toolbarTabCount(incognito: isPrivate) > 1 else { return }

        // Wait a beat so chrome finishes layout after opening a second tab.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) { [weak self] in
            guard let self else { return }
            guard self.addressBarSwipeTip == nil else { return }
            guard !AppSettings.didShowAddressBarSwipeTip else { return }
            guard self.presentedViewController == nil else { return }
            guard !self.addressBar.isHidden, self.addressBar.superview != nil else { return }
            let isPrivate = self.tabManager.selectedTab?.isIncognito ?? false
            guard self.tabManager.toolbarTabCount(incognito: isPrivate) > 1 else { return }

            self.addressBarSwipeTip = AddressBarSwipeTipView.present(in: self.view, anchoring: self.addressBar) { [weak self] in
                self?.markAddressBarSwipeTipSeen()
            }
            AppAnalytics.logTipShown(tipID: "address_bar_swipe")
        }
    }

    private func markAddressBarSwipeTipSeen() {
        guard !AppSettings.didShowAddressBarSwipeTip || addressBarSwipeTip != nil else { return }
        AppSettings.didShowAddressBarSwipeTip = true
        if let tip = addressBarSwipeTip {
            addressBarSwipeTip = nil
            tip.removeFromSuperview()
        }
    }

    private func configureWebController(_ web: WebViewController, for tab: BrowserTab? = nil) {
        web.delegate = self
        if let tab {
            web.navigationHistory = tab.navigationHistory
        }
        web.onPageCleanerActiveChanged = { [weak self, weak web] active in
            guard let self = self, let web = web else { return }
            guard self.tabManager.selectedTab?.webController === web else { return }
            self.addressBar.setPageCleanerActive(active)
        }
    }

    private func showWeb(for tab: BrowserTab) {
        setBrowserChromeHiddenForHub(false)
        let web: WebViewController
        if let existing = tab.webController {
            web = existing
            configureWebController(web, for: tab)
        } else {
            web = makeWebController(for: tab)
            configureWebController(web, for: tab)
            tab.webController = web
            if let url = tab.url {
                // Restore without pushing a duplicate history entry.
                tab.navigationHistory.suppressNextRecord = true
                DispatchQueue.main.async {
                    web.load(url: url)
                }
            }
        }
        tab.lastAccessed = Date()
        embed(web)
        MediaPlaybackSupport.noteTabBecameActive(in: web.webView)
        web.applyPageCleanerIfNeeded()
        addressBar.setURLText(Self.addressBarDisplayText(for: tab.url ?? web.webView?.url))
        tabManager.evictExcessWebViews(protecting: tab)
        refreshToolbar()
    }

    private func presentTabSwitcher() {
        setChromeCollapsed(false, animated: false)
        view.layoutIfNeeded()

        // Never block the switcher on WKWebView.takeSnapshot — a slow/frozen page can
        // delay or never deliver the callback, which made the tabs button feel dead.
        if tabManager.selectedTab?.isNewTabPage == true {
            tabManager.selectedTab?.snapshot = nil
        }

        // The page on screen already belongs to this Space, so the switcher
        // can show its tabs without asking for the Space lock again.
        if let tab = tabManager.selectedTab,
           !tab.isIncognito,
           !AppLockCoordinator.shared.hidesProtectedContent {
            SpaceLockStore.markUnlocked(tab.containerID)
        }

        let switcher = TabSwitcherViewController(tabManager: tabManager)
        switcher.delegate = self
        switcher.onAccountsChanged = { [weak self] in
            self?.refreshAccountChip()
        }
        switcher.onRequestRebuildWebViews = { [weak self] in
            self?.scheduleFullWebViewRebuild()
        }
        // Keep the browser (and WKWebView) in the window so HTML5 / YouTube audio keeps playing.
        switcher.modalPresentationStyle = .overFullScreen
        switcher.modalTransitionStyle = .coverVertical

        present(switcher, animated: true) { [weak self] in
            guard let self else { return }
            if self.tabManager.selectedTab?.webController?.isPictureInPictureActive != true {
                MediaPlaybackSupport.resumeMediaIfNeeded(in: self.tabManager.selectedTab?.webController?.webView)
            }

            let reload: () -> Void = { [weak switcher] in
                switcher?.reloadPreviews()
            }
            if let tab = self.tabManager.selectedTab, !tab.isNewTabPage {
                self.captureSnapshot(for: tab, completion: reload)
            }
            self.refreshBackgroundTabSnapshots(completion: reload)
        }
    }

    private func presentMenu() {
        // Page actions and app library share one sheet (former ··· + ≡ menus).
        // First tap: Split View intro; afterward open the menu as usual.
        if maybeShowAccountWow(thenOpenMenu: true) { return }
        presentPageRichMenu()
    }

    private func presentPageRichMenu() {
        setChromeCollapsed(false, animated: true)
        let tab = tabManager.selectedTab
        let context = PageRichMenuContext(
            url: tab?.url,
            title: tab?.title ?? "",
            isIncognito: tab?.isIncognito ?? false,
            userAgentMode: tab?.userAgentMode ?? .automatic,
            adBlockerEnabled: AppSettings.trackerProtectionEnabled,
            hasLoadablePage: tab?.isNewTabPage != true && tab?.url != nil
        )
        let menu = PageRichMenuViewController(context: context)
        menu.delegate = self
        configurePageRichMenuPresentation(menu)
        present(menu, animated: true) { [weak self] in
            guard self?.tabManager.selectedTab?.webController?.isPictureInPictureActive != true else { return }
            MediaPlaybackSupport.resumeMediaIfNeeded(in: self?.tabManager.selectedTab?.webController?.webView)
        }
    }

    private func configurePageRichMenuPresentation(_ menu: UIViewController) {
        // Size-class based (not idiom) — Duo inner display / Split View can be regular width.
        let regularWidth = LayoutSupport.prefersRegularWidthLayout(
            in: traitCollection,
            bounds: view.bounds.size
        )
        if regularWidth {
            menu.modalPresentationStyle = .formSheet
            let width = min(max(view.bounds.width * 0.72, 560), 720)
            let height = min(max(view.bounds.height * 0.86, 640), 920)
            menu.preferredContentSize = CGSize(width: width, height: height)
            return
        }
        menu.modalPresentationStyle = .pageSheet
        if let sheet = menu.sheetPresentationController {
            sheet.prefersGrabberVisible = true
            // ~68% of available height so the first content cards sit comfortably in view.
            let pageMenu = UISheetPresentationController.Detent.custom(
                identifier: .init("pageRichMenu")
            ) { context in
                min(context.maximumDetentValue * 0.68, context.maximumDetentValue)
            }
            sheet.detents = [pageMenu, .large()]
            sheet.selectedDetentIdentifier = pageMenu.identifier
        }
    }

    private func captureSnapshot(for tab: BrowserTab, completion: (() -> Void)?) {
        guard AppSettings.showTabsPreviewImages else {
            completion?()
            return
        }
        if tab.isNewTabPage {
            tab.snapshot = nil
            TabSnapshotStore.remove(for: tab.id)
            completion?()
            return
        }
        guard let web = tab.webController else {
            completion?()
            return
        }
        // Snapshotting a WebView that owns system PiP stalls the floating video.
        if web.isPictureInPictureActive || PipSession.isOwner(web) {
            if let snapshot = tab.snapshot {
                TabSnapshotStore.save(snapshot, for: tab.id)
            }
            completion?()
            return
        }

        var finished = false

        web.captureSnapshot { [weak tab] image in
            DispatchQueue.main.async {
                if AppSettings.showTabsPreviewImages, let image {
                    let thumb = TabSnapshotStore.thumbnailForMemory(image)
                    tab?.snapshot = thumb
                    if let id = tab?.id {
                        TabSnapshotStore.save(image, for: id)
                    }
                }
                // Snapshot pauses some players — only resume the *selected* tab.
                // Background tabs stay paused (opening Tabs must not revive them).
                if let tab,
                   tab.id == self.tabManager.selectedTab?.id,
                   tab.webController?.isPictureInPictureActive != true {
                    MediaPlaybackSupport.resumeMediaIfNeeded(in: tab.webController?.webView)
                }
                // Completion at most once — late snapshots after the timeout still update the image.
                guard !finished else { return }
                finished = true
                completion?()
            }
        }
        // Frozen / hung content processes may never invoke takeSnapshot's callback.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            guard !finished else { return }
            finished = true
            completion?()
        }
    }

    /// Capture tab previews one at a time to avoid parallel WK snapshot pressure.
    private func captureSnapshotsSerially(tabs: [BrowserTab], index: Int, completion: @escaping () -> Void) {
        guard index < tabs.count else {
            completion()
            return
        }
        let tab = tabs[index]
        if tab.webController != nil {
            captureSnapshot(for: tab) { [weak self] in
                self?.captureSnapshotsSerially(tabs: tabs, index: index + 1, completion: completion)
            }
        } else if let snapshot = tab.snapshot {
            TabSnapshotStore.save(snapshot, for: tab.id)
            captureSnapshotsSerially(tabs: tabs, index: index + 1, completion: completion)
        } else {
            captureSnapshotsSerially(tabs: tabs, index: index + 1, completion: completion)
        }
    }

    /// Refresh previews for non-selected tabs that still have a live WebView.
    private func refreshBackgroundTabSnapshots(completion: (() -> Void)?) {
        guard AppSettings.showTabsPreviewImages else {
            completion?()
            return
        }
        let selectedID = tabManager.selectedTab?.id
        let candidates = tabManager.tabs.filter {
            $0.id != selectedID && !$0.isNewTabPage && $0.webController != nil
        }
        guard !candidates.isEmpty else {
            completion?()
            return
        }
        captureSnapshotsSerially(tabs: candidates, index: 0) {
            completion?()
        }
    }

    private func openLibraryList(isBookmarks: Bool) {
        let containerID = tabManager.selectedTab.flatMap { $0.isIncognito ? nil : $0.containerID }
            ?? tabManager.resolvedLastActiveContainerID
        let sheet = LibrarySheetViewController(initialMode: isBookmarks ? .bookmarks : .history, containerID: containerID)
        if let tab = tabManager.selectedTab,
           !tab.isIncognito,
           !tab.isNewTabPage,
           let url = tab.url {
            sheet.currentPageURL = url
            sheet.currentPageTitle = tab.title
        }
        sheet.onSelectURL = { [weak self] url in
            self?.dismiss(animated: true) {
                self?.openWebpageClosingPreviousTabs(url)
            }
        }
        let nav = UINavigationController(rootViewController: sheet)
        nav.overrideUserInterfaceStyle = BrowserTheme.preferredUserInterfaceStyle
        BrowserTheme.applyNavigationBar(to: nav.navigationBar)
        if #available(iOS 15.0, *) {
            if let sheetPC = nav.sheetPresentationController {
                sheetPC.detents = [.large()]
                sheetPC.prefersGrabberVisible = true
            }
        }
        present(nav, animated: true)
    }

    private func openMySongs() {
        let containerID = tabManager.selectedTab.flatMap { $0.isIncognito ? nil : $0.containerID }
            ?? tabManager.resolvedLastActiveContainerID
        let list = MySongsViewController(containerID: containerID)
        list.onSelectURL = { [weak self] url in
            self?.dismiss(animated: true) {
                self?.openWebpageClosingPreviousTabs(url)
            }
        }
        let nav = UINavigationController(rootViewController: list)
        nav.overrideUserInterfaceStyle = BrowserTheme.preferredUserInterfaceStyle
        BrowserTheme.applyNavigationBar(to: nav.navigationBar)
        if let sheetPC = nav.sheetPresentationController {
            sheetPC.detents = [.large()]
            sheetPC.prefersGrabberVisible = true
        }
        present(nav, animated: true)
    }

    private func openWatchLater() {
        if tabManager.selectedTab?.isIncognito == true {
            Toast.show("Not available in Private Browsing", from: self)
            return
        }
        let containerID = tabManager.selectedTab.flatMap { $0.isIncognito ? nil : $0.containerID }
            ?? tabManager.resolvedLastActiveContainerID
        let list = WatchLaterViewController()
        list.containerID = containerID
        if let tab = tabManager.selectedTab, !tab.isIncognito, !tab.isNewTabPage, let url = tab.url {
            list.currentPageURL = url
            list.currentPageTitle = tab.title
        }
        list.onSelectURL = { [weak self] url in
            self?.dismiss(animated: true) {
                self?.openWebpageClosingPreviousTabs(url)
            }
        }
        let nav = UINavigationController(rootViewController: list)
        nav.overrideUserInterfaceStyle = BrowserTheme.preferredUserInterfaceStyle
        BrowserTheme.applyNavigationBar(to: nav.navigationBar)
        if let sheetPC = nav.sheetPresentationController {
            sheetPC.detents = [.large()]
            sheetPC.prefersGrabberVisible = true
        }
        present(nav, animated: true)
    }

    private func addCurrentPageToWatchLater() {
        guard let tab = tabManager.selectedTab else { return }
        if tab.isIncognito {
            Toast.show("Not available in Private Browsing", from: self)
            return
        }
        guard let url = tab.url, !tab.isNewTabPage else {
            Toast.show("No page to save", from: self)
            return
        }
        if WatchLaterStore.shared.add(title: tab.title, url: url, containerID: tab.containerID) != nil {
            AppAnalytics.logLibrarySave(library: "watch_later", action: "add", host: AppAnalytics.privacyHost(url))
            if OfflineMediaCopyrightPolicy.restrictsAudioVideo(on: url) {
                Toast.show(
                    "Added to Watch Later. \(OfflineMediaCopyrightPolicy.watchLaterNotice)",
                    from: self
                )
            } else {
                Toast.show("Added to Watch Later", from: self)
            }
            tab.webController?.cacheCurrentPageForWatchLater(matching: url)
        } else {
            Toast.show("Already in Watch Later", from: self)
        }
    }
}

extension BrowserViewController: TabManagerDelegate {
    func tabManagerDidUpdate(_ manager: TabManager) {
        refreshToolbar()
        refreshAccountChip()
    }

    func tabManager(_ manager: TabManager, didSelect tab: BrowserTab) {
        showSelectedTab()
    }
}

extension BrowserViewController: AddressBarViewDelegate {
    func addressBarDidSubmit(_ text: String) {
        addressSuggestions.hide()
        setChromeCollapsed(false, animated: true)
        let resolved = URLInputResolver.classify(text)
        switch resolved.kind {
        case .search:
            AppAnalytics.logSearch(engineID: SearchEngineManager.current.id, source: "address_bar")
        case .url, .emptyHome:
            break
        }
        if resolved.kind == .emptyHome {
            navigate(to: resolved.url)
        } else {
            openWebpageClosingPreviousTabs(resolved.url)
        }
    }

    func addressBarDidBeginEditing() {
        dismissBackHistoryMenu()
        setChromeCollapsed(false, animated: true)
        // Ensure the field shows the full URL while editing (not a stale compact label).
        if let url = tabManager.selectedTab?.url ?? tabManager.selectedTab?.webController?.webView?.url {
            let full = Self.addressBarDisplayText(for: url)
            if !full.isEmpty {
                addressBar.setURLTextForcing(full)
            }
        }
        refreshAddressBarSuggestions(query: addressBar.textField.text ?? "")
    }

    func addressBarDidEndEditing() {
        // Delay hide so a tap on a suggestion can finish (resignFirstResponder runs first).
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.addressBar.textField.isFirstResponder { return }
            self.addressSuggestions.hide()
        }
    }

    func addressBarTextDidChange(_ text: String) {
        refreshAddressBarSuggestions(query: text)
    }

    private func refreshAddressBarSuggestions(query: String) {
        guard let tab = tabManager.selectedTab, !tab.isIncognito else {
            addressSuggestions.hide()
            return
        }
        // After begin-editing we select-all; show recent matches against the typed query.
        // When the field still holds the full page URL (just focused), treat as empty → recent list.
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let currentURLText = Self.addressBarDisplayText(for: tab.url ?? tab.webController?.webView?.url)
        let effectiveQuery: String = {
            if !currentURLText.isEmpty, trimmed == currentURLText { return "" }
            return trimmed
        }()
        let suggestions = HistoryStore.shared.addressBarSuggestions(
            matching: effectiveQuery,
            containerID: tab.containerID
        )
        addressSuggestions.show(suggestions)
        // Keep suggestions above chrome so row taps are not stolen by the bottom bar.
        view.bringSubviewToFront(chromeHost)
        view.bringSubviewToFront(addressSuggestions)
    }

    func addressBarDidTapReload() {
        addressSuggestions.hide()
        setChromeCollapsed(false, animated: true)
        tabManager.selectedTab?.webController?.reload()
    }

    func addressBarDidTapHideToolbar() {
        addressSuggestions.hide()
        setImmersiveBrowsing(true, animated: true, announce: true)
    }

    func addressBarDidTapBack() {
        addressSuggestions.hide()
        tabManager.selectedTab?.webController?.goBack()
    }

    func addressBarDidTapForward() {
        tabManager.selectedTab?.webController?.goForward()
    }

    func addressBarDidTapRichMenu() {
        presentPageRichMenu()
    }

    func addressBarCanSwipeToPreviousTab() -> Bool {
        tabManager.canSelectAdjacentTab(offset: -1)
    }

    func addressBarCanSwipeToNextTab() -> Bool {
        tabManager.canSelectAdjacentTab(offset: 1)
    }

    func addressBarTitleForAdjacentTab(offset: Int) -> String? {
        guard let tab = tabManager.tab(adjacentOffset: offset) else { return nil }
        if let host = tab.url?.host, !host.isEmpty { return host }
        if tab.isNewTabPage { return "New Tab".l10n }
        let title = tab.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? "Tab" : title
    }

    func addressBarSwipeDidUpdate(offset: CGFloat, width: CGFloat) {
        updateContentSwipe(offset: offset, addressWidth: width)
    }

    func addressBarDidSwipeToPreviousTab() {
        markAddressBarSwipeTipSeen()
        finishContentSwipe(selectOffset: -1)
    }

    func addressBarDidSwipeToNextTab() {
        markAddressBarSwipeTipSeen()
        finishContentSwipe(selectOffset: 1)
    }

    private func updateContentSwipe(offset: CGFloat, addressWidth: CGFloat) {
        let width = max(contentClipView.bounds.width, view.bounds.width, 1)
        let scale = width / max(addressWidth, 1)
        let contentOffset = offset * scale

        if abs(offset) < 0.5 {
            contentContainer.transform = .identity
            adjacentTabPreview.transform = .identity
            adjacentTabPreview.isHidden = true
            adjacentTabPreview.image = nil
            preparedAdjacentTabOffset = nil
            return
        }

        let towardNext = offset < 0
        let adj = towardNext ? 1 : -1
        if preparedAdjacentTabOffset != adj {
            preparedAdjacentTabOffset = adj
            if let tab = tabManager.selectedTab {
                captureSnapshot(for: tab, completion: nil)
            }
            configureAdjacentPreview(forTabOffset: adj)
        }

        contentContainer.transform = CGAffineTransform(translationX: contentOffset, y: 0)
        let peekStart: CGFloat = towardNext ? width : -width
        adjacentTabPreview.transform = CGAffineTransform(translationX: peekStart + contentOffset, y: 0)
        adjacentTabPreview.isHidden = false
    }

    private func configureAdjacentPreview(forTabOffset offset: Int) {
        guard let tab = tabManager.tab(adjacentOffset: offset) else {
            adjacentTabPreview.image = nil
            adjacentTabPreview.backgroundColor = BrowserTheme.background
            return
        }
        if let snapshot = tab.snapshot {
            adjacentTabPreview.image = snapshot
            adjacentTabPreview.backgroundColor = .clear
        } else if tab.isNewTabPage {
            adjacentTabPreview.image = nil
            adjacentTabPreview.backgroundColor = tab.isIncognito ? BrowserTheme.privateBackground : BrowserTheme.background
        } else {
            adjacentTabPreview.image = nil
            adjacentTabPreview.backgroundColor = BrowserTheme.card
            // Best-effort live snapshot for a smoother peek.
            tab.webController?.captureSnapshot { [weak self, weak tab] image in
                guard let self = self, let tab = tab, let image else { return }
                let thumb = TabSnapshotStore.thumbnailForMemory(image)
                tab.snapshot = thumb
                if AppSettings.showTabsPreviewImages {
                    TabSnapshotStore.save(image, for: tab.id)
                }
                guard self.preparedAdjacentTabOffset == offset else { return }
                self.adjacentTabPreview.image = thumb
            }
        }
    }

    private func finishContentSwipe(selectOffset: Int) {
        contentContainer.transform = .identity
        adjacentTabPreview.transform = .identity
        adjacentTabPreview.isHidden = true
        adjacentTabPreview.image = nil
        preparedAdjacentTabOffset = nil
        if tabManager.selectAdjacentTab(offset: selectOffset) {
            showSelectedTab()
        }
    }

    func addressBarDidChoosePageCleaner(urlOnly: Bool) {
        tabManager.selectedTab?.webController?.enterPageCleaner(urlOnly: urlOnly)
        addressBar.setPageCleanerActive(tabManager.selectedTab?.webController?.isPageCleanerActive == true)
        applyWebEditorChromeHidden(
            tabManager.selectedTab?.webController?.isPageCleanerActive == true,
            animated: true
        )
    }

    func addressBarDidExitPageCleaner() {
        tabManager.selectedTab?.webController?.exitPageCleaner()
        addressBar.setPageCleanerActive(false)
        applyWebEditorChromeHidden(false, animated: false)
        setChromeCollapsed(false, animated: true)
    }

    func addressBarDidChangeWebEditorActive(_ active: Bool) {
        applyWebEditorChromeHidden(active, animated: true)
    }

    func addressBarDidRequestWebEditorRules() {
        AppAnalytics.logWebEditorAction(
            action: "rules",
            host: AppAnalytics.privacyHost(tabManager.selectedTab?.url ?? tabManager.selectedTab?.webController?.webView?.url)
        )
        let list = PageCleanerRulesViewController(showsCloseButton: true)
        let nav = UINavigationController(rootViewController: list)
        nav.overrideUserInterfaceStyle = BrowserTheme.preferredUserInterfaceStyle
        BrowserTheme.applyNavigationBar(to: nav.navigationBar)
        if #available(iOS 15.0, *) {
            if let sheet = nav.sheetPresentationController {
                sheet.detents = [.large()]
                sheet.prefersGrabberVisible = true
            }
        }
        present(nav, animated: true)
    }

    func addressBarDidTapCompactExpand() {
        // Cleaner mode stays on the capsule until Exit.
        guard tabManager.selectedTab?.webController?.isPageCleanerActive != true else { return }
        setChromeCollapsed(false, animated: true)
    }

    func addressBarDidChangeCleanerMenuVisible(_ visible: Bool, extraHeight: CGFloat) {
        let compact = isChromeCollapsed
            || tabManager.selectedTab?.webController?.isPageCleanerActive == true
        let baseAddress = compact ? BrowserTheme.chromeCompactPillHeight : BrowserTheme.addressBarHeight
        let baseChrome = compact ? BrowserTheme.chromeCompactHeight : BrowserTheme.chromeHeight
        addressBar.snp.updateConstraints { make in
            make.height.equalTo(baseAddress + extraHeight)
        }
        chromeHeightConstraint?.update(offset: baseChrome + extraHeight)
        if compact {
            applyCompactChromeLayout(true)
        }
        UIView.animate(withDuration: 0.18) {
            self.view.layoutIfNeeded()
        }
    }

    func addressBarDidTapShield(blockCount: Int) {
        let url = tabManager.selectedTab?.url
        let protectionOn = SiteBlockingStore.isProtectionOn(for: url)
        let measured = AppSettings.trackerProtectionEnabled && AppSettings.accurateBlockCountEnabled
        AppAnalytics.logPrivacyReport(
            host: AppAnalytics.privacyHost(url),
            blockedCount: measured ? blockCount : nil,
            protectionOn: protectionOn
        )
        let report = PrivacyReportViewController(
            protectionOn: protectionOn,
            blockedCount: measured ? blockCount : nil,
            countIsMeasured: measured,
            pageHost: SiteBlockingStore.hostKey(for: url),
            pageBlockingOn: protectionOn
        )
        report.onBlockingSettings = { [weak self] in self?.openSettings() }
        report.onErase = { [weak self] in self?.presentEraseBrowsingData() }
        report.onClearSite = { [weak self] in self?.confirmClearSiteData() }
        report.onTurnOnBlocking = { [weak self] in
            AppSettings.trackerProtectionEnabled = true
            if let host = SiteBlockingStore.hostKey(for: self?.tabManager.selectedTab?.url) {
                SiteBlockingStore.setAllowed(host, allowed: false)
            }
        }
        report.onPageBlockingChanged = { [weak self] on in
            guard let host = SiteBlockingStore.hostKey(for: self?.tabManager.selectedTab?.url) else { return }
            if on {
                if !AppSettings.trackerProtectionEnabled {
                    AppSettings.trackerProtectionEnabled = true
                }
                SiteBlockingStore.setAllowed(host, allowed: false)
            } else {
                SiteBlockingStore.setAllowed(host, allowed: true)
            }
        }
        presentSheet(report)
    }

    private func presentSheet(_ root: UIViewController) {
        let nav = UINavigationController(rootViewController: root)
        nav.overrideUserInterfaceStyle = BrowserTheme.preferredUserInterfaceStyle
        BrowserTheme.applyNavigationBar(to: nav.navigationBar)
        if let sheet = nav.sheetPresentationController {
            sheet.detents = [.medium(), .large()]
            sheet.prefersGrabberVisible = true
            if #available(iOS 16.0, *) {
                sheet.selectedDetentIdentifier = .medium
            }
        }
        present(nav, animated: true)
    }

    func presentEraseBrowsingData() {
        let mode: EraseBrowsingDataViewController.Mode
        if tabManager.selectedTab?.isIncognito == true {
            mode = .privateTabs
        } else if let tab = tabManager.selectedTab {
            let container = tabManager.container(id: tab.containerID) ?? tabManager.sortedContainers.first
            let name = container?.name ?? tabManager.containerName(for: tab)
            let sessionID = container?.sessionID ?? tabManager.sessionID(for: tab)
            mode = .space(name: name, containerID: tab.containerID, sessionID: sessionID)
        } else {
            return
        }
        let spaces = tabManager.sortedContainers.map { ($0.id, $0.sessionID) }
        let erase = EraseBrowsingDataViewController(mode: mode, allSpaces: spaces)
        erase.onFinished = { [weak self] outcome in
            guard let self else { return }
            switch outcome {
            case .closedPrivateTabs:
                self.tabManager.closeAllIncognitoTabs()
                self.showSelectedTab()
                Toast.show("Browsing data erased".l10n, from: self)
            case .erasedSpaces(let ids):
                self.resetSpacesAfterErase(ids)
                Toast.show("Browsing data erased".l10n, from: self)
            }
        }
        presentSheet(erase)
    }

    private func resetSpacesAfterErase(_ ids: [UUID]) {
        for containerID in ids {
            let tabIDs = tabManager.normalTabs.filter { $0.containerID == containerID }.map(\.id)
            for tabID in tabIDs {
                tabManager.closeTab(id: tabID)
            }
            _ = tabManager.addTab(incognito: false, select: true, containerID: containerID)
        }
        showSelectedTab()
    }

    private func confirmClearSiteData() {
        guard let tab = tabManager.selectedTab, !tab.isIncognito,
              let host = SiteBlockingStore.hostKey(for: tab.url) else { return }
        let sessionID = tabManager.sessionID(for: tab)
        let alert = UIAlertController(
            title: "Clear data for this site",
            message: "Clear cookies and site data for \(host) in this Space?",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "Cancel".l10n, style: .cancel))
        alert.addAction(UIAlertAction(title: "Clear data for this site", style: .destructive) { [weak self] _ in
            BrowsingDataEraser.clearSiteData(host: host, sessionID: sessionID) {
                guard let self else { return }
                self.tabManager.selectedTab?.webController?.reload()
                Toast.show("Site data cleared", from: self)
            }
        })
        present(alert, animated: true)
    }

    private func presentPrivacyExplained() {
        let info = PrivacyInfoViewController()
        let nav = UINavigationController(rootViewController: info)
        nav.overrideUserInterfaceStyle = BrowserTheme.preferredUserInterfaceStyle
        BrowserTheme.applyNavigationBar(to: nav.navigationBar)
        info.navigationItem.rightBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .done,
            target: self,
            action: #selector(dismissPrivacyExplained)
        )
        present(nav, animated: true)
    }

    @objc private func dismissPrivacyExplained() {
        dismiss(animated: true)
    }
}

extension BrowserViewController: AddressBarSuggestionsViewDelegate {
    func addressBarSuggestions(_ view: AddressBarSuggestionsView, didSelect item: HistoryItem) {
        let url = item.navigationURL
            ?? URLInputResolver.resolve(item.urlString)
        AppAnalytics.logAddressSuggestTap(host: AppAnalytics.privacyHost(url))
        addressSuggestions.hide()
        addressBar.textField.resignFirstResponder()
        setChromeCollapsed(false, animated: true)
        openWebpageClosingPreviousTabs(url)
    }
}

extension BrowserViewController: BottomToolbarViewDelegate {
    func toolbarDidTapAccount() {
        dismissBackHistoryMenu()
        presentTabSwitcher()
    }

    func toolbarDidLongPressAccount() {
        dismissBackHistoryMenu()
        guard let targetID = tabManager.quickSwitchTargetAccountID() else {
            presentAccountSwitcher()
            return
        }
        switchToAccountWithFeedback(targetID)
    }

    func toolbarDidTapBack() {
        dismissBackHistoryMenu()
        // On Home after leaving a page via Home/Back: restore that webpage.
        if tabManager.selectedTab?.isNewTabPage == true,
           let returnID = chromeReturnTabID,
           let returnTab = tabManager.tabs.first(where: { $0.id == returnID }) {
            chromeReturnTabID = nil
            AppAnalytics.logHomeNav(
                action: "back_to_page",
                host: AppAnalytics.privacyHost(returnTab.url)
            )
            tabManager.selectTab(id: returnID)
            showSelectedTab()
            return
        }
        let tab = tabManager.selectedTab
        let web = tab?.webController
        if web?.canGoBack == true {
            web?.goBack()
            return
        }
        // No web history: Back goes to Home; Back from Home can restore this tab.
        guard let tab, !tab.isNewTabPage, tab.url != nil else { return }
        chromeReturnTabID = tab.id
        AppAnalytics.logHomeNav(
            action: "home_from_page",
            host: AppAnalytics.privacyHost(tab.url)
        )
        openHomeTabPreservingReturn()
    }

    func toolbarDidLongPressBack() {
        guard let web = tabManager.selectedTab?.webController, web.canGoBack else { return }
        let items = Array(web.backHistoryMenuItems().prefix(16))
        guard !items.isEmpty else { return }
        presentBackHistoryMenu(items)
    }

    private func presentBackHistoryMenu(_ items: [BackHistoryMenuItem]) {
        dismissBackHistoryMenu()

        let panel = UIView()
        panel.backgroundColor = BrowserTheme.elevated
        panel.layer.cornerRadius = 14
        panel.layer.cornerCurve = .continuous
        panel.layer.borderWidth = 1
        panel.layer.borderColor = UIColor.white.withAlphaComponent(0.12).cgColor
        panel.layer.shadowColor = UIColor.black.cgColor
        panel.layer.shadowOpacity = 0.35
        panel.layer.shadowRadius = 12
        panel.layer.shadowOffset = CGSize(width: 0, height: 4)
        panel.clipsToBounds = false

        let scroll = UIScrollView()
        scroll.showsVerticalScrollIndicator = true
        scroll.alwaysBounceVertical = false
        scroll.clipsToBounds = true
        scroll.layer.cornerRadius = 14
        scroll.layer.cornerCurve = .continuous
        panel.addSubview(scroll)

        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 0
        stack.alignment = .fill
        scroll.addSubview(stack)

        for (idx, item) in items.enumerated() {
            let row = makeBackHistoryRow(item: item)
            stack.addArrangedSubview(row)
            if idx < items.count - 1 {
                let sep = UIView()
                sep.backgroundColor = UIColor.white.withAlphaComponent(0.08)
                sep.snp.makeConstraints { $0.height.equalTo(1 / UIScreen.main.scale) }
                stack.addArrangedSubview(sep)
            }
        }

        view.addSubview(panel)
        backHistoryMenuView = panel

        let rowHeight: CGFloat = 52
        let maxHeight = min(CGFloat(items.count) * rowHeight, min(view.bounds.height * 0.45, 320))
        scroll.snp.makeConstraints { make in
            make.edges.equalToSuperview()
        }
        stack.snp.makeConstraints { make in
            make.edges.equalTo(scroll.contentLayoutGuide)
            make.width.equalTo(scroll.frameLayoutGuide)
        }
        panel.snp.makeConstraints { make in
            make.leading.trailing.equalToSuperview().inset(BrowserTheme.chromeCardInset)
            make.bottom.equalTo(chromeHost.snp.top).offset(-8)
            make.height.equalTo(maxHeight)
        }

        installBackHistoryDismissGestures()
        attachBackHistoryPageScrollDismissal()

        panel.alpha = 0
        panel.transform = CGAffineTransform(translationX: 0, y: 8)
        UIView.animate(withDuration: 0.18) {
            panel.alpha = 1
            panel.transform = .identity
        }
        view.bringSubviewToFront(panel)
        view.bringSubviewToFront(chromeHost)
    }

    private func makeBackHistoryRow(item: BackHistoryMenuItem) -> UIView {
        let row = UIButton(type: .system)
        row.contentHorizontalAlignment = .leading

        let title = UILabel()
        title.text = item.title
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        title.textColor = BrowserTheme.textPrimary
        title.lineBreakMode = .byTruncatingTail

        let subtitle = UILabel()
        subtitle.text = item.url.absoluteString
        subtitle.font = .systemFont(ofSize: 12, weight: .regular)
        subtitle.textColor = BrowserTheme.textSecondary
        subtitle.lineBreakMode = .byTruncatingMiddle

        let labels = UIStackView(arrangedSubviews: [title, subtitle])
        labels.axis = .vertical
        labels.spacing = 2
        labels.isUserInteractionEnabled = false
        row.addSubview(labels)
        labels.snp.makeConstraints { make in
            make.leading.trailing.equalToSuperview().inset(14)
            make.centerY.equalToSuperview()
        }
        row.snp.makeConstraints { $0.height.equalTo(52) }

        row.addAction(UIAction { [weak self] _ in
            self?.dismissBackHistoryMenu()
            self?.tabManager.selectedTab?.webController?.goBackInHistory(item)
        }, for: .touchUpInside)
        return row
    }

    private func installBackHistoryDismissGestures() {
        removeBackHistoryDismissGestures()

        let tap = UITapGestureRecognizer(target: self, action: #selector(backHistoryOutsideInteracted(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = self

        let pan = UIPanGestureRecognizer(target: self, action: #selector(backHistoryOutsideInteracted(_:)))
        pan.cancelsTouchesInView = false
        pan.delegate = self
        pan.maximumNumberOfTouches = 1

        for gesture in [tap as UIGestureRecognizer, pan] {
            view.addGestureRecognizer(gesture)
            backHistoryDismissGestures.append(gesture)
        }
    }

    private func attachBackHistoryPageScrollDismissal() {
        detachBackHistoryPageScrollDismissal()
        guard let scrollView = tabManager.selectedTab?.webController?.webView?.scrollView else { return }
        scrollView.panGestureRecognizer.addTarget(self, action: #selector(backHistoryPagePanned(_:)))
        let pageTap = UITapGestureRecognizer(target: self, action: #selector(backHistoryOutsideInteracted(_:)))
        pageTap.cancelsTouchesInView = false
        pageTap.delegate = self
        scrollView.addGestureRecognizer(pageTap)
        backHistoryDismissGestures.append(pageTap)
        backHistoryObservedScrollView = scrollView
    }

    private func detachBackHistoryPageScrollDismissal() {
        if let scrollView = backHistoryObservedScrollView {
            scrollView.panGestureRecognizer.removeTarget(self, action: #selector(backHistoryPagePanned(_:)))
        }
        backHistoryObservedScrollView = nil
    }

    private func removeBackHistoryDismissGestures() {
        detachBackHistoryPageScrollDismissal()
        for gesture in backHistoryDismissGestures {
            gesture.view?.removeGestureRecognizer(gesture)
        }
        backHistoryDismissGestures.removeAll()
    }

    @objc private func backHistoryPagePanned(_ gesture: UIPanGestureRecognizer) {
        guard backHistoryMenuView != nil else { return }
        guard gesture.state == .began || gesture.state == .changed else { return }
        dismissBackHistoryMenu()
    }

    @objc private func backHistoryOutsideInteracted(_ gesture: UIGestureRecognizer) {
        guard backHistoryMenuView != nil else { return }
        if gesture is UIPanGestureRecognizer {
            guard gesture.state == .began else { return }
        } else {
            guard gesture.state == .ended else { return }
        }
        guard let panel = backHistoryMenuView else { return }
        let point = gesture.location(in: panel)
        if panel.point(inside: point, with: nil) { return }
        dismissBackHistoryMenu()
    }

    private func dismissBackHistoryMenu() {
        removeBackHistoryDismissGestures()
        guard let panel = backHistoryMenuView else { return }
        backHistoryMenuView = nil
        UIView.animate(withDuration: 0.15, animations: {
            panel.alpha = 0
            panel.transform = CGAffineTransform(translationX: 0, y: 6)
        }, completion: { _ in
            panel.removeFromSuperview()
        })
    }

    func toolbarDidTapForward() {
        dismissBackHistoryMenu()
        let web = tabManager.selectedTab?.webController
        if web?.canGoForward == true {
            chromeReturnTabID = nil
            web?.goForward()
            return
        }
    }

    func toolbarDidTapHome() {
        dismissBackHistoryMenu()
        // Remember the current webpage so Back on Home can return to it.
        if let tab = tabManager.selectedTab, !tab.isNewTabPage, tab.url != nil {
            chromeReturnTabID = tab.id
            AppAnalytics.logHomeNav(
                action: "home_from_page",
                host: AppAnalytics.privacyHost(tab.url)
            )
        }
        openHomeTabPreservingReturn()
    }

    func toolbarDidTapNewTab() {
        dismissBackHistoryMenu()
        chromeReturnTabID = nil
        let containerID = tabManager.selectedTab.flatMap { $0.isIncognito ? nil : $0.containerID }
        _ = tabManager.addTab(incognito: false, select: true, containerID: containerID)
        showSelectedTab()
    }

    func toolbarDidTapTabs() {
        dismissBackHistoryMenu()
        presentTabSwitcher()
    }

    func toolbarDidTapMenu() {
        dismissBackHistoryMenu()
        presentMenu()
    }

    func toolbarDidTapPictureInPicture() {
        dismissBackHistoryMenu()
        performMenuAction(.pictureInPicture)
    }
}

extension BrowserViewController: UIGestureRecognizerDelegate {
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        backHistoryDismissGestures.contains(gestureRecognizer)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard backHistoryDismissGestures.contains(gestureRecognizer) else { return true }
        guard let panel = backHistoryMenuView else { return false }
        let point = touch.location(in: panel)
        // Keep menu row taps / internal scrolling exclusive to the panel.
        return !panel.point(inside: point, with: nil)
    }
}

extension BrowserViewController: AccountHubViewControllerDelegate {
    func accountHubDidRequestClose(_ hub: AccountHubViewController) {
        leaveAccountHubIfNeeded(hub) { [weak self] in
            guard let self else { return }

            // Already on a real page (typical after dismissing overlay) — just stay there.
            if let selected = self.tabManager.selectedTab,
               !selected.isIncognito,
               !selected.isNewTabPage {
                self.showSelectedTab()
                return
            }

            let accountID = hub.previewAccountID
                ?? self.tabManager.selectedTab?.containerID
                ?? self.tabManager.defaultContainer.id
            let sameAccount = self.tabManager.tabs
                .filter {
                    !$0.isIncognito && !$0.isNewTabPage && $0.containerID == accountID
                }
                .sorted { $0.lastAccessed > $1.lastAccessed }
            let anyReal = self.tabManager.tabs
                .filter { !$0.isIncognito && !$0.isNewTabPage }
                .sorted { $0.lastAccessed > $1.lastAccessed }

            if let tab = sameAccount.first ?? anyReal.first {
                self.tabManager.selectTab(id: tab.id)
                self.showSelectedTab()
            } else {
                Toast.show(AppL10n.string(.hubCloseNoTabsHint), from: self)
            }
        }
    }

    func accountHubDidRequestSettings(_ hub: AccountHubViewController) {
        leaveAccountHubIfNeeded(hub) { [weak self] in
            self?.openSettings()
        }
    }

    func accountHubDidRequestPremium(_ hub: AccountHubViewController) {
        PremiumCoordinator.presentPaywall(from: hub, source: "home")
    }

    func accountHubDidRequestManageAccounts(_ hub: AccountHubViewController) {
        presentAccountManager(from: hub)
    }

    func accountHub(_ hub: AccountHubViewController, didSelectTabID tabID: UUID, accountID: UUID) {
        // Close hub first (overlay), then open the chosen tab in the browser.
        leaveAccountHubIfNeeded(hub) { [weak self] in
            guard let self else { return }
            guard self.tabManager.tabs.contains(where: { $0.id == tabID }) else { return }
            // Avoid switchToAccount() — it picks the most-recent tab, not the tapped one.
            self.tabManager.selectTab(id: tabID)
            // selectTab notifies the delegate, but ensure UI commits even if already selected.
            self.showSelectedTab()
            self.refreshAccountChip()
        }
    }

    func accountHub(_ hub: AccountHubViewController, didRequestNewTabInAccount accountID: UUID) {
        leaveAccountHubIfNeeded(hub) { [weak self] in
            guard let self else { return }
            _ = self.tabManager.addTab(incognito: false, select: true, containerID: accountID)
            self.showSelectedTab()
            self.refreshAccountChip()
        }
    }

    func accountHub(_ hub: AccountHubViewController, didRequestOpenURL url: URL, accountID: UUID) {
        leaveAccountHubIfNeeded(hub) { [weak self] in
            guard let self else { return }
            self.openURLInNewTab(url, containerID: accountID)
            self.refreshAccountChip()
        }
    }

    func accountHub(_ hub: AccountHubViewController, didRequestMenuAction action: MenuAction) {
        leaveAccountHubIfNeeded(hub) { [weak self] in
            self?.performMenuAction(action)
        }
    }

    func accountHub(_ hub: AccountHubViewController, didSwitchToAccount accountID: UUID) {
        guard let container = tabManager.container(id: accountID) else { return }
        if hub.isOverlay {
            // Overlay only previews; keep main browser selection until the hub closes.
            hub.applySpaceChrome(spaceColor: AccountColor.color(for: container))
            return
        }
        let applySwitch = { [weak self] in
            guard let self else { return }
            let spaceCount = self.tabManager.sortedContainers.count
            if self.tabManager.adoptContainerOnCurrentNewTab(accountID) {
                AppAnalytics.logSpaceSwitch(
                    spaceName: container.name,
                    source: "hub_swipe",
                    spaceCount: spaceCount
                )
                AppReviewPrompt.recordSpaceSwitch()
                self.applyPrivateChrome(false)
                self.refreshAccountChip()
                AppReviewPrompt.maybeRequest(
                    from: self,
                    trigger: "hub_swipe",
                    spaceCount: spaceCount
                )
                return
            }
            _ = self.tabManager.switchToAccount(accountID)
            AppAnalytics.logSpaceSwitch(
                spaceName: container.name,
                source: "hub",
                spaceCount: spaceCount
            )
            AppReviewPrompt.recordSpaceSwitch()
            self.showSelectedTab()
            self.refreshAccountChip()
            AppReviewPrompt.maybeRequest(
                from: self,
                trigger: "hub_switch",
                spaceCount: spaceCount
            )
        }
        if SpaceLockStore.requiresUnlock(accountID) {
            presentSpaceUnlock(for: accountID) { success in
                guard success else { return }
                applySwitch()
            }
            return
        }
        applySwitch()
    }

    private func leaveAccountHubIfNeeded(_ hub: AccountHubViewController, then: @escaping () -> Void) {
        guard hub.isOverlay else {
            then()
            return
        }
        // Prefer dismissing from the hub itself so we always tear down the overlay page.
        if hub.presentingViewController != nil {
            hub.dismiss(animated: true, completion: then)
        } else if presentedViewController != nil {
            dismiss(animated: true, completion: then)
        } else {
            then()
        }
    }
}

extension BrowserViewController: NewTabViewControllerDelegate {
    func newTabDidRequestIncognito() {
        _ = tabManager.addTab(incognito: true, select: true)
        showSelectedTab()
    }

    func newTabDidOpenURL(_ url: URL) {
        openWebpageClosingPreviousTabs(url)
    }

    func newTabDidTapSeeMoreContinue() {
        openLibraryList(isBookmarks: false)
    }

    func newTabDidRequestEditShortcuts() {}

    func newTabDidRequestSettings() {
        openSettings()
    }

    func newTabDidRequestAccountSwitch() {
        presentAccountSwitcher()
    }

    func newTabDidRequestAddAccount() {
        presentAddAccount()
    }
}

extension BrowserViewController: PrivateNewTabViewControllerDelegate {
    func privateNewTabDidRequestClosePrivate() {
        tabManager.closeAllIncognitoTabs()
        showSelectedTab()
    }
}

extension BrowserViewController: WebViewControllerDelegate {
    func webViewController(_ controller: WebViewController, didScroll deltaY: CGFloat, offsetY: CGFloat) {
        guard tabManager.selectedTab?.webController === controller else { return }
        guard tabManager.selectedTab?.isNewTabPage != true, !addressBar.isHidden else { return }
        // Ignore programmatic offset / layout changes from chrome show/hide.
        guard !isAdjustingChromeLayout else { return }

        // Allow drag + fling. Nested short-video pans also report through here.
        let scrollView = controller.webView?.scrollView
        let userScrolling = scrollView?.isDragging == true || scrollView?.isDecelerating == true
        // Nested pan path uses offsetY >= 21 even when the root scroller stays at 0.
        let nestedScrollHint = offsetY > 20 && scrollView?.isDragging != true && scrollView?.isDecelerating != true
        guard userScrolling || nestedScrollHint else { return }

        if backHistoryMenuView != nil {
            dismissBackHistoryMenu()
        }

        // Cleaner mode locks the capsule chrome; scrolling must not expand or end cleaner.
        let cleanerLocked = controller.isPageCleanerActive

        // Near the true top of the root scroller, scrolling back up restores full chrome.
        // Do not force-expand when nested short-video pages keep offset ≈ 0 while swiping.
        if offsetY <= 20, deltaY < 0 {
            scrollAccumulator = 0
            if !cleanerLocked {
                setChromeCollapsed(false, animated: true)
            }
            return
        }

        scrollAccumulator += deltaY
        if scrollAccumulator > chromeScrollThreshold {
            // Content moving up → shrink to bottom domain pill
            scrollAccumulator = 0
            setChromeCollapsed(true, animated: true)
        } else if scrollAccumulator < -chromeScrollThreshold {
            // Content moving down → restore full chrome (blocked while cleaner is active).
            scrollAccumulator = 0
            if !cleanerLocked {
                setChromeCollapsed(false, animated: true)
            }
        }
    }

    func webViewController(_ controller: WebViewController, didUpdateTitle title: String?) {
        guard let tab = tabManager.tabs.first(where: { $0.webController === controller }) else { return }
        tab.title = (title?.isEmpty == false) ? title! : (tab.url?.host ?? "Untitled")
        tabManager.persistSessionIfNeeded()
    }

    func webViewController(_ controller: WebViewController, didUpdateURL url: URL?) {
        guard let tab = tabManager.tabs.first(where: { $0.webController === controller }) else { return }
        // Ignore nil — provisional failures clear WKWebView.url and would wipe the address bar.
        guard let url else { return }
        let previousHost = tab.url?.host
        tab.url = url
        tab.isNewTabPage = false
        if previousHost != url.host {
            tab.clearSessionAvatar()
        }
        if tabManager.selectedTab?.id == tab.id {
            addressBar.setURLText(Self.addressBarDisplayText(for: url))
            addressBar.setBlockCount(0)
            addressBar.setFocusIndicator(active: AppSettings.hideShortsEnabled && YouTubeDarkMode.isYouTube(url))
            if isChromeCollapsed {
                applyCompactChromeLayout(true)
            }
            refreshToolbar()
            let scheme = url.scheme?.lowercased() ?? ""
            if scheme == "http" || scheme == "https" {
                maybeShowAdsDiscoveryTip()
            }
        }
        if !tab.isIncognito, !url.absoluteString.hasPrefix("about:") {
            HistoryStore.shared.add(title: tab.title, url: url, containerID: tab.containerID)
        }
        tabManager.persistSessionIfNeeded()
    }

    func webViewController(_ controller: WebViewController, didUpdateProgress progress: Double, isLoading: Bool) {
        guard tabManager.selectedTab?.webController === controller else { return }
        applyLoadingProgress(progress, isLoading: isLoading)
    }

    func webViewController(_ controller: WebViewController, didUpdateBlockCount count: Int) {
        guard tabManager.selectedTab?.webController === controller else { return }
        addressBar.setBlockCount(count)
        if count > 0 {
            maybeShowAdsDiscoveryTip()
        }
    }

    func webViewControllerDidReportYouTubeDegraded(_ controller: WebViewController) {
        guard tabManager.selectedTab?.webController === controller else { return }
        Toast.show("YouTube filter degraded — try updating filters in Settings", from: self)
    }

    func webViewController(_ controller: WebViewController, didUpdateNavigationState canGoBack: Bool, canGoForward: Bool) {
        guard tabManager.selectedTab?.webController === controller else { return }
        refreshToolbar()
    }

    func webViewController(_ controller: WebViewController, requestNewTabFor url: URL) {
        XSiteProbe.log("browser.requestNewTab", [
            "url": url.absoluteString,
            "from": controller.webView?.url?.absoluteString ?? "nil"
        ])
        let parent = tabManager.tabs.first(where: { $0.webController === controller })
            ?? tabManager.selectedTab
        openURLInNewTab(url, incognito: parent?.isIncognito ?? false, inheritContainerFrom: parent)
    }

    func webViewController(_ controller: WebViewController, didDetectSessionAvatar url: URL?) {
        guard let tab = tabManager.tabs.first(where: { $0.webController === controller }) else { return }
        guard !tab.isIncognito else { return }
        if let url {
            guard tab.sessionAvatarURL != url else { return }
            tab.sessionAvatarURL = url
            URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
                guard let data, let image = UIImage(data: data) else { return }
                DispatchQueue.main.async {
                    guard tab.sessionAvatarURL == url else { return }
                    tab.sessionAvatar = image
                    self?.reloadPresentedTabSwitcherPreviews()
                }
            }.resume()
        } else if tab.sessionAvatarURL != nil || tab.sessionAvatar != nil {
            tab.clearSessionAvatar()
            reloadPresentedTabSwitcherPreviews()
        }
    }

    func webViewController(_ controller: WebViewController, suggestComputerUserAgentFor siteName: String) {
        guard tabManager.selectedTab?.webController === controller else { return }
        guard let tab = tabManager.selectedTab else { return }
        guard presentedViewController == nil else { return }
        let host = (tab.url?.host ?? siteName).lowercased()
        guard !tab.dismissedDesktopUAHintHosts.contains(host) else { return }
        guard !tab.userAgentSettings.looksLikeComputer else { return }

        let alert = UIAlertController(
            title: "Use Computer for \(siteName)?",
            message: "This site is easier to sign in with a Computer user agent. This only changes this tab.",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "Use Computer", style: .default) { [weak self] _ in
            self?.applyComputerUserAgent(to: tab)
        })
        alert.addAction(UIAlertAction(title: "Choose User Agent", style: .default) { [weak self] _ in
            tab.dismissedDesktopUAHintHosts.insert(host)
            self?.presentTabUserAgentPicker()
        })
        alert.addAction(UIAlertAction(title: "Not Now", style: .cancel) { _ in
            tab.dismissedDesktopUAHintHosts.insert(host)
        })
        present(alert, animated: true)
    }

    func webViewController(_ controller: WebViewController, autoApplyComputerUserAgentFor siteName: String) {
        // Prefer the tab that owns this web view (Split View panes are often not selectedTab).
        let tab = tabManager.tabs.first(where: { $0.webController === controller })
            ?? (tabManager.selectedTab?.webController === controller ? tabManager.selectedTab : nil)
        guard let tab else { return }
        let host = (controller.webView?.url?.host ?? tab.url?.host ?? "").lowercased()
        // Remember the apex too so www / web dismissals stay in sync.
        let apex = host.split(separator: ".").suffix(2).joined(separator: ".")
        if !host.isEmpty {
            guard !tab.dismissedDesktopUAHintHosts.contains(host),
                  !tab.dismissedDesktopUAHintHosts.contains(apex) else { return }
        }
        guard !tab.userAgentSettings.looksLikeComputer else { return }
        // WebViewController already set Computer UA on the request; only persist + toast here.
        applyComputerUserAgent(to: tab, reloadWebView: false)
    }

    func webViewController(_ controller: WebViewController, didOfferOfflineVideo candidate: PageMediaCandidate) {
        // Intentionally unused: offline media is user-triggered via Watch Later (no auto “save video” prompts).
        _ = controller
        _ = candidate
    }

    private func applyComputerUserAgent(to tab: BrowserTab, reloadWebView: Bool = true) {
        let settings = TabUserAgentSettings(userAgentMode: .desktop, customUserAgent: nil)
        tab.applyUserAgentSettings(settings)
        if let host = tab.url?.host?.lowercased() {
            tab.dismissedDesktopUAHintHosts.insert(host)
            let apex = host.split(separator: ".").suffix(2).joined(separator: ".")
            if !apex.isEmpty {
                tab.dismissedDesktopUAHintHosts.insert(apex)
            }
        }
        tab.webController?.applyTabUserAgentSettings(settings, reload: reloadWebView)
        tabManager.persistSessionIfNeeded()
        Toast.show("This tab looks like: Computer", from: self)
    }

    private func reloadPresentedTabSwitcherPreviews() {
        var explorer: UIViewController? = presentedViewController
        while let current = explorer {
            if let switcher = current as? TabSwitcherViewController {
                switcher.reloadPreviews()
                return
            }
            if let nav = current as? UINavigationController {
                explorer = nav.topViewController
            } else {
                explorer = current.presentedViewController
            }
        }
    }

    func webViewControllerDidFail(_ controller: WebViewController, error: Error) {}

    func webViewController(_ controller: WebViewController, present vc: UIViewController) {
        presentAfterClearingPresented(vc)
    }

    /// Ensures we are not already presenting (e.g. leftover alert) before showing another VC.
    private func presentAfterClearingPresented(_ vc: UIViewController) {
        if let presented = presentedViewController {
            ScreenshotPerf.mark(
                "ui.present.waitDismiss",
                extra: String(describing: type(of: presented))
            )
            presented.dismiss(animated: false) { [weak self] in
                self?.presentAfterClearingPresented(vc)
            }
            return
        }
        PlatformSupport.configurePopover(vc, sourceView: view)
        present(vc, animated: true)
        ScreenshotPerf.mark("ui.present.started", extra: String(describing: type(of: vc)))
    }

    func webViewController(_ controller: WebViewController, warnDangerous url: URL, proceed: @escaping () -> Void) {
        let alert = UIAlertController(
            title: "This site may be dangerous",
            message: "X Browser blocked this page because it matches a known lookalike or phishing pattern. Go Back is recommended.\n\n" + (url.host ?? url.absoluteString),
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "Go Back", style: .cancel))
        alert.addAction(UIAlertAction(title: "Continue".l10n, style: .destructive, handler: { _ in proceed() }))
        present(alert, animated: true)
    }
}

extension BrowserViewController: TabSwitcherViewControllerDelegate {
    func tabSwitcherDidClose() {
        dismiss(animated: true) {
            self.showSelectedTab()
            if self.tabManager.selectedTab?.webController?.isPictureInPictureActive != true {
                MediaPlaybackSupport.resumeMediaIfNeeded(in: self.tabManager.selectedTab?.webController?.webView)
            }
        }
    }

    func tabSwitcherDidRequestNewTab(incognito: Bool, containerID: UUID?) {
        dismiss(animated: true) {
            _ = self.tabManager.addTab(incognito: incognito, select: true, containerID: containerID)
            self.showSelectedTab()
        }
    }

    func tabSwitcherDidRequestOpenURLInNewTab(_ url: URL, containerID: UUID?) {
        dismiss(animated: true) {
            // Reuse only within the destination Space; other Spaces keep their own tab for the same URL.
            if let existing = self.existingWebpageTab(
                matching: url,
                incognito: false,
                containerID: containerID
            ) {
                self.tabManager.selectTab(id: existing.id)
                self.showSelectedTab()
                return
            }
            self.openURLInNewTab(url, incognito: false, containerID: containerID)
        }
    }

    func tabSwitcherDidRequestAccountHub() {
        dismiss(animated: true) { [weak self] in
            self?.presentAccountHub()
        }
    }
}

extension BrowserViewController: MenuViewControllerDelegate {
    func menuDidSelect(_ action: MenuAction) {
        dismiss(animated: true) { [weak self] in
            self?.performMenuAction(action)
        }
    }

    func performMenuAction(_ action: MenuAction) {
        if let feature = Self.analyticsFeature(for: action) {
            AppAnalytics.logFeatureUse(
                feature: feature,
                source: "menu",
                host: AppAnalytics.privacyHost(tabManager.selectedTab?.url)
            )
        }
        switch action {
        case .bookmarks:
            openLibraryList(isBookmarks: true)
        case .history:
            openLibraryList(isBookmarks: false)
        case .watchLater:
            openWatchLater()
        case .readingList:
            openReadingList()
        case .mySongs:
            openMySongs()
        case .downloads:
            if tabManager.selectedTab?.isIncognito == true {
                Toast.show("Downloads are disabled in Private Browsing", from: self)
                return
            }
            openDownloads()
        case .settings:
            openSettings()
        case .accounts:
            presentAccountSwitcher()
        case .compareAccounts:
            presentDualAccountCompare()
        case .setDefaultBrowser:
            guard DefaultBrowserFeature.isEnabled else { return }
            AppAnalytics.logDefaultBrowserTap(source: "menu")
            openDefaultBrowserSettings()
        case .passwords:
            openPasswords()
        case .backgroundGallery:
            openAppearance(focus: .wallpaper)
        case .theme:
            openAppearance(focus: .theme)
        case .feedback:
            openFeedback()
        case .reload:
            tabManager.selectedTab?.webController?.reload()
            Toast.show("Reloaded", from: self)
        case .newTab:
            let containerID = tabManager.selectedTab.flatMap { $0.isIncognito ? nil : $0.containerID }
            _ = tabManager.addTab(incognito: false, select: true, containerID: containerID)
            showSelectedTab()
        case .newIncognitoTab:
            _ = tabManager.addTab(incognito: true, select: true)
            showSelectedTab()
        case .addBookmark:
            guard let tab = tabManager.selectedTab else { return }
            if tab.isIncognito {
                Toast.show("Not available in Private Browsing", from: self)
                return
            }
            guard let url = tab.url else {
                Toast.show("No page to bookmark", from: self)
                return
            }
            if BookmarkStore.shared.add(title: tab.title, url: url, containerID: tab.containerID) {
                AppAnalytics.logBookmarkAdd(host: AppAnalytics.privacyHost(url))
                Toast.show("Bookmark added", from: self)
            } else {
                Toast.show("Already bookmarked", from: self)
            }
        case .addReadingList:
            addCurrentPageToWatchLater()
        case .readerMode:
            tabManager.selectedTab?.webController?.openReaderMode()
        case .findInPage:
            tabManager.selectedTab?.webController?.showFindInPage()
        case .pictureInPicture:
            PipProbe.log("menu.pip.tap", [
                "host": tabManager.selectedTab?.url?.host ?? "?",
                "url": tabManager.selectedTab?.url?.absoluteString ?? "",
                "settingOn": AppSettings.pictureInPictureEnabled,
                "hasWeb": tabManager.selectedTab?.webController != nil
            ])
            guard AppSettings.pictureInPictureEnabled else {
                Toast.show("Picture in Picture is off in Settings", from: self)
                return
            }
            guard let web = tabManager.selectedTab?.webController else {
                PipProbe.log("menu.pip.fail", ["why": "noWebController"])
                Toast.show("No playable video for PiP", from: self)
                return
            }
            web.startPictureInPictureFromUserTap(showFailureToast: true) { [weak self] ok in
                guard let self else { return }
                PipProbe.log("menu.pip.completion", [
                    "ok": ok,
                    "detail": web.lastPipEnterDetail,
                    "path": "userTap"
                ])
                guard !ok else { return }
                let detail = web.lastPipEnterDetail
                if detail.contains("unsupported") {
                    Toast.show("PiP isn't available for this video", from: self)
                } else if detail.isEmpty {
                    return
                } else {
                    #if DEBUG
                    Toast.show("PiP failed: \(detail)", from: self)
                    #else
                    Toast.show("No playable video for PiP", from: self)
                    #endif
                }
            }
        case .share:
            guard let url = tabManager.selectedTab?.url else {
                Toast.show("No page to share", from: self)
                return
            }
            let activity = UIActivityViewController(activityItems: [url], applicationActivities: nil)
            PlatformSupport.configurePopover(activity, sourceView: view)
            present(activity, animated: true)
        case .userAgent:
            presentTabUserAgentPicker()
        case .sharePDF:
            tabManager.selectedTab?.webController?.sharePDF()
        case .downloadFile:
            tabManager.selectedTab?.webController?.downloadCurrentIfFile()
        case .screenshot:
            tabManager.selectedTab?.webController?.screenshot()
        case .longScreenshot:
            tabManager.selectedTab?.webController?.longScreenshot()
        case .pageCleaner:
            enterWebCleanerMode()
        case .hideToolbar:
            setImmersiveBrowsing(true, animated: true, announce: true)
        case .copyURL:
            guard let url = tabManager.selectedTab?.url else {
                Toast.show("No URL to copy", from: self)
                return
            }
            UIPasteboard.general.string = url.absoluteString
            Toast.show("URL copied", from: self)
        case .aboutSite:
            presentAboutSite()
        case .addToHomepage:
            guard let tab = tabManager.selectedTab else { return }
            if tab.isIncognito {
                Toast.show("Not available in Private Browsing", from: self)
                return
            }
            guard let url = tab.url else {
                Toast.show("No page to add", from: self)
                return
            }
            if NavigationStore.shared.containsFavorite(url: url, containerID: tab.containerID) {
                Toast.show("Already in Favorites".l10n, from: self)
            } else {
                let title = tab.title.trimmingCharacters(in: .whitespacesAndNewlines)
                let ok = NavigationStore.shared.addToHome(
                    title: title.isEmpty ? (url.host ?? "Site") : title,
                    url: url,
                    containerID: tab.containerID
                )
                Toast.show(ok ? "Added to Favorites" : "Already in Favorites".l10n, from: self)
                accountHubController?.reloadFromExternalChange()
            }
        case .printPage:
            tabManager.selectedTab?.webController?.printPage()
        case .translate:
            guard let url = tabManager.selectedTab?.url else {
                Toast.show("No page to translate", from: self)
                return
            }
            let encoded = url.absoluteString.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? url.absoluteString
            guard let translateURL = URL(string: "https://translate.google.com/translate?sl=auto&tl=en&u=\(encoded)") else { return }
            navigate(to: translateURL)
        case .changeTextSize:
            presentTextSizePicker()
        case .adBlocker:
            AppSettings.trackerProtectionEnabled.toggle()
            let on = AppSettings.trackerProtectionEnabled
            Toast.show(on ? "Ad blocker on" : "Ad blocker off", from: self)
        case .allowSiteBlocking:
            guard let host = SiteBlockingStore.hostKey(for: tabManager.selectedTab?.url) else { return }
            SiteBlockingStore.setAllowed(host, allowed: true)
            Toast.show("Ads & trackers allowed on this site", from: self)
        case .blockSiteBlocking:
            guard let host = SiteBlockingStore.hostKey(for: tabManager.selectedTab?.url) else { return }
            SiteBlockingStore.setAllowed(host, allowed: false)
            Toast.show("Blocking on for this site", from: self)
        case .clearSiteData:
            confirmClearSiteData()
        case .reportBrokenSite:
            reportBrokenSite()
        case .eraseBrowsingData:
            presentEraseBrowsingData()
        case .placeholder(let name):
            Toast.show("\(name) coming soon", from: self)
        }
    }

    /// Maps menu actions to `feature_use` ids. Nil skips logging (noise / already tracked).
    private static func analyticsFeature(for action: MenuAction) -> String? {
        switch action {
        case .bookmarks: return "bookmarks"
        case .history: return "history"
        case .watchLater: return "watch_later"
        case .readingList: return "reading_list"
        case .mySongs: return "my_songs"
        case .downloads: return "downloads"
        case .accounts: return "spaces_switcher"
        case .compareAccounts: return nil // logged as split_view
        case .newIncognitoTab: return "private_tab"
        case .readerMode: return "reader_mode"
        case .findInPage: return "find_in_page"
        case .screenshot: return "screenshot"
        case .longScreenshot: return "long_screenshot"
        case .pageCleaner: return nil // web_editor_* events
        case .pictureInPicture: return nil // pip_enter
        case .hideToolbar: return "immersive"
        case .passwords: return "passwords"
        case .adBlocker: return "ad_blocker_toggle"
        case .allowSiteBlocking: return "site_allow_ads"
        case .blockSiteBlocking: return "site_block_ads"
        case .clearSiteData: return "clear_site_data"
        case .eraseBrowsingData: return "erase"
        case .reportBrokenSite: return "report_broken_site"
        case .addToHomepage: return "add_favorite"
        case .translate: return "translate"
        case .share, .sharePDF, .downloadFile: return "share_or_download"
        case .setDefaultBrowser: return nil
        case .settings, .reload, .newTab, .addBookmark, .addReadingList,
             .userAgent, .copyURL, .aboutSite, .printPage, .changeTextSize,
             .backgroundGallery, .theme, .feedback, .placeholder:
            return nil
        }
    }

    private func presentAboutSite() {
        guard let tab = tabManager.selectedTab, let url = tab.url else {
            Toast.show("No site info", from: self)
            return
        }
        let host = url.host ?? url.absoluteString
        let message = [
            "Title: \(tab.title.isEmpty ? "—" : tab.title)",
            "URL: \(url.absoluteString)"
        ].joined(separator: "\n")
        let alert = UIAlertController(title: host, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Copy URL", style: .default) { _ in
            UIPasteboard.general.string = url.absoluteString
            Toast.show("URL copied", from: self)
        })
        if var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            components.path = "/"
            components.query = nil
            components.fragment = nil
            if let home = components.url {
                alert.addAction(UIAlertAction(title: "Open Site Home", style: .default) { [weak self] _ in
                    self?.navigate(to: home)
                })
            }
        }
        alert.addAction(UIAlertAction(title: "OK".l10n, style: .cancel))
        present(alert, animated: true)
    }

    private func presentTextSizePicker() {
        guard let web = tabManager.selectedTab?.webController else {
            Toast.show("No page loaded", from: self)
            return
        }
        let alert = UIAlertController(title: "Change text size", message: nil, preferredStyle: .actionSheet)
        let options: [(String, CGFloat)] = [
            ("Smaller", 0.85),
            ("Default", 1.0),
            ("Larger", 1.25),
            ("Largest", 1.5)
        ]
        for (title, zoom) in options {
            alert.addAction(UIAlertAction(title: title, style: .default) { _ in
                web.setPageZoom(zoom)
                Toast.show(title, from: self)
            })
        }
        alert.addAction(UIAlertAction(title: "Cancel".l10n, style: .cancel))
        if let pop = alert.popoverPresentationController {
            pop.sourceView = addressBar
            pop.sourceRect = addressBar.bounds
        }
        present(alert, animated: true)
    }

    private func openSettings() {
        let settings = SettingsViewController()
        settings.tabManager = tabManager
        settings.onRequestRebuildWebViews = { [weak self] in
            self?.scheduleFullWebViewRebuild()
        }
        settings.onAccountsChanged = { [weak self] in
            self?.refreshAccountChip()
        }
        let nav = UINavigationController(rootViewController: settings)
        nav.overrideUserInterfaceStyle = BrowserTheme.preferredUserInterfaceStyle
        BrowserTheme.applyNavigationBar(to: nav.navigationBar)
        present(nav, animated: true)
    }

    private func openAppearance(focus: AppearanceSettingsViewController.FocusSection) {
        let appearance = AppearanceSettingsViewController(focus: focus)
        let nav = UINavigationController(rootViewController: appearance)
        nav.overrideUserInterfaceStyle = BrowserTheme.preferredUserInterfaceStyle
        BrowserTheme.applyNavigationBar(to: nav.navigationBar)
        present(nav, animated: true)
    }

    private func openDefaultBrowserSettings() {
        // iOS 18.3+: open the system Default Apps panel (Browser App lives there).
        // Earlier iOS: Default Browser App is under this app’s Settings page.
        if #available(iOS 18.3, *) {
            if let url = URL(string: UIApplication.openDefaultApplicationsSettingsURLString) {
                UIApplication.shared.open(url, options: [:]) { [weak self] success in
                    DispatchQueue.main.async {
                        guard let self else { return }
                        if success {
                            Toast.show("Choose Browser App under Default Apps", from: self)
                        } else {
                            self.openAppSettingsForDefaultBrowser()
                        }
                    }
                }
                return
            }
        }
        openAppSettingsForDefaultBrowser()
    }

    private func openAppSettingsForDefaultBrowser() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
        Toast.show("Set X Browser as Default Browser App in Settings".l10n, from: self)
    }

    private func reportBrokenSite() {
        let host = SiteBlockingStore.hostKey(for: tabManager.selectedTab?.url) ?? "unknown"
        let address = "gaowei85714@gmail.com"
        let subject = "Broken site with blocking: \(host)"
        let page = tabManager.selectedTab?.url?.absoluteString ?? ""
        if MFMailComposeViewController.canSendMail() {
            let mail = MFMailComposeViewController()
            mail.mailComposeDelegate = self
            mail.setToRecipients([address])
            mail.setSubject(subject)
            if !page.isEmpty {
                mail.setMessageBody(page, isHTML: false)
            }
            present(mail, animated: true)
            return
        }
        presentBrokenSiteMailFallback(address: address, subject: subject, page: page)
    }

    /// Simulator and devices without a Mail account cannot open `mailto:` — show the note instead of failing silently.
    private func presentBrokenSiteMailFallback(address: String, subject: String, page: String) {
        let note = [subject, page].filter { !$0.isEmpty }.joined(separator: "\n")
        let alert = UIAlertController(
            title: "Report a broken site",
            message: "Mail isn’t set up on this device. Send this note to \(address).\n\n\(note)",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "Copy".l10n, style: .default) { [weak self] _ in
            UIPasteboard.general.string = "\(address)\n\(note)"
            guard let self else { return }
            Toast.show("Report copied", from: self)
        })
        alert.addAction(UIAlertAction(title: "Open Mail", style: .default) { [weak self] _ in
            self?.openBrokenSiteMailto(address: address, subject: subject, page: page)
        })
        alert.addAction(UIAlertAction(title: "Cancel".l10n, style: .cancel))
        present(alert, animated: true)
    }

    private func openBrokenSiteMailto(address: String, subject: String, page: String) {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let encodedSubject = subject.addingPercentEncoding(withAllowedCharacters: allowed) ?? subject
        let encodedBody = page.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        guard let url = URL(string: "mailto:\(address)?subject=\(encodedSubject)&body=\(encodedBody)") else { return }
        UIApplication.shared.open(url, options: [:]) { [weak self] success in
            DispatchQueue.main.async {
                guard let self, !success else { return }
                UIPasteboard.general.string = "\(address)\n\(subject)\n\(page)"
                Toast.show("Report copied", from: self)
            }
        }
    }

    private func openFeedback() {
        let address = "feedback@mmbrowser.app"
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = address
        components.queryItems = [
            URLQueryItem(name: "subject", value: "X Browser Feedback")
        ]
        if let url = components.url, UIApplication.shared.canOpenURL(url) {
            UIApplication.shared.open(url)
        } else {
            UIPasteboard.general.string = address
            Toast.show("Feedback email copied", from: self)
        }
    }

    private func openReadingList() {
        let spaceID = tabManager.selectedTab.flatMap { $0.isIncognito ? nil : $0.containerID }
            ?? tabManager.resolvedLastActiveContainerID
        let list = ReadingListViewController(containerID: spaceID)
        list.onOpenURL = { [weak self] url in self?.openWebpageClosingPreviousTabs(url) }
        let nav = UINavigationController(rootViewController: list)
        nav.overrideUserInterfaceStyle = BrowserTheme.preferredUserInterfaceStyle
        BrowserTheme.applyNavigationBar(to: nav.navigationBar)
        present(nav, animated: true)
    }

    private func openDownloads() {
        let list = DownloadsViewController()
        let nav = UINavigationController(rootViewController: list)
        nav.overrideUserInterfaceStyle = BrowserTheme.preferredUserInterfaceStyle
        BrowserTheme.applyNavigationBar(to: nav.navigationBar)
        present(nav, animated: true)
    }

    private func openPasswords() {
        PasswordVaultGate.unlockIfNeeded(from: self) { [weak self] ok in
            guard let self, ok else { return }
            let spaceID = self.tabManager.selectedTab.flatMap { $0.isIncognito ? nil : $0.containerID }
                ?? self.tabManager.resolvedLastActiveContainerID
            let list = PasswordsViewController(containerID: spaceID)
            let nav = UINavigationController(rootViewController: list)
            nav.overrideUserInterfaceStyle = BrowserTheme.preferredUserInterfaceStyle
            BrowserTheme.applyNavigationBar(to: nav.navigationBar)
            self.present(nav, animated: true)
        }
    }

    private func presentTabUserAgentPicker() {
        guard let tab = tabManager.selectedTab else { return }
        let picker = TabUserAgentPickerViewController(
            settings: tab.userAgentSettings,
            isIncognito: tab.isIncognito
        )
        picker.delegate = self
        let nav = UINavigationController(rootViewController: picker)
        nav.overrideUserInterfaceStyle = BrowserTheme.preferredUserInterfaceStyle
        BrowserTheme.applyNavigationBar(to: nav.navigationBar)
        if #available(iOS 15.0, *) {
            if let sheet = nav.sheetPresentationController {
                sheet.detents = [.medium(), .large()]
                sheet.prefersGrabberVisible = true
            }
        }
        present(nav, animated: true)
    }
}

extension BrowserViewController: TabUserAgentPickerDelegate {
    func tabUserAgentPicker(_ picker: TabUserAgentPickerViewController, didSelect settings: TabUserAgentSettings) {
        guard let tab = tabManager.selectedTab else { return }
        tab.applyUserAgentSettings(settings)
        tab.webController?.applyTabUserAgentSettings(settings)
        tabManager.persistSessionIfNeeded()
        picker.dismiss(animated: true) {
            Toast.show("This tab looks like: \(settings.userAgentMode.displayName)", from: self)
        }
    }
}

extension BrowserViewController: MFMailComposeViewControllerDelegate {
    func mailComposeController(
        _ controller: MFMailComposeViewController,
        didFinishWith result: MFMailComposeResult,
        error: Error?
    ) {
        controller.dismiss(animated: true)
    }
}

extension BrowserViewController: PageRichMenuViewControllerDelegate {
    func pageRichMenuDidSelect(_ action: MenuAction) {
        dismiss(animated: true) { [weak self] in
            self?.performMenuAction(action)
        }
    }
}

extension BrowserViewController: DualAccountCompareViewControllerDelegate {
    func dualAccountCompareDidClose(_ controller: DualAccountCompareViewController) {
        AppAnalytics.logSplitView(action: "close", spaceCount: tabManager.sortedContainers.count)
    }

    func dualAccountCompare(
        _ controller: DualAccountCompareViewController,
        didKeepAccount id: UUID,
        url: URL?
    ) {
        applySplitViewKeep(accountID: id, url: url)
    }

    func applySplitViewKeep(accountID: UUID, url: URL?) {
        _ = tabManager.switchToAccount(accountID)
        showSelectedTab()
        if let url {
            let current = tabManager.selectedTab?.url
            let alreadyShowing = current?.host == url.host && current?.path == url.path
            if !alreadyShowing {
                navigate(to: url)
            }
        }
        let name = tabManager.container(id: accountID)?.name ?? "Space"
        Toast.show("Continued in \(name)", from: self)
        refreshAccountChip()
        let spaceCount = tabManager.sortedContainers.count
        AppAnalytics.logSplitView(action: "keep", spaceCount: spaceCount)
        AppReviewPrompt.maybeRequest(
            from: self,
            trigger: "split_view_keep",
            spaceCount: spaceCount
        )
    }
}

extension BrowserViewController: AccountSwitcherViewControllerDelegate {
    func accountSwitcher(_ controller: AccountSwitcherViewController, didSelectAccount id: UUID) {
        controller.dismiss(animated: true) { [weak self] in
            self?.switchToAccountWithFeedback(id)
        }
    }

    func accountSwitcherDidRequestManage(_ controller: AccountSwitcherViewController) {
        controller.dismiss(animated: true) { [weak self] in
            self?.presentAccountManager()
        }
    }

    func accountSwitcherDidRequestAddCustom(_ controller: AccountSwitcherViewController) {
        controller.dismiss(animated: true) { [weak self] in
            self?.presentAddAccount()
        }
    }

    func accountSwitcher(_ controller: AccountSwitcherViewController, didRequestAddTemplate template: ContainerTemplate) {
        PremiumCoordinator.ensureCanCreateSpace(
            from: controller,
            currentCount: tabManager.containers.count
        ) { [weak self, weak controller] in
            guard let self, let controller else { return }
            let existingNames = self.tabManager.containers.map(\.name)
            let name = self.tabManager.uniqueAccountName(
                base: template.suggestedName(existingNames: existingNames)
            )
            let draft = template.makeContainer(
                name: name,
                sortIndex: self.tabManager.containers.count,
                colorIndex: self.tabManager.containers.count % AccountColor.palette.count
            )
            guard let created = self.tabManager.addContainer(draft) else {
                Toast.show("Could not create space", from: controller)
                return
            }
            let homeURL = template.homeURL
            let offerSecondFacebook = template == .facebook
                && !self.tabManager.containers.contains(where: {
                    $0.id != created.id && ($0.templateID == ContainerTemplate.facebook.rawValue
                        || $0.name.localizedCaseInsensitiveContains("facebook"))
                })
            controller.dismiss(animated: true) {
                self.switchToAccountWithFeedback(
                    created.id,
                    subtitle: homeURL == nil
                        ? "\(template.displayName) space ready"
                        : "Opening \(template.displayName) Web…"
                )
                if let homeURL {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        self.navigate(to: homeURL)
                        if offerSecondFacebook {
                            Toast.show(
                                "Add another Facebook Space for a second login".l10n,
                                from: self,
                                actionTitle: "Add Space".l10n,
                                action: { [weak self] in
                                    self?.quickAddSecondFacebookSpace()
                                },
                                duration: 4.0
                            )
                        }
                    }
                }
            }
        }
    }

    private func quickAddSecondFacebookSpace() {
        PremiumCoordinator.ensureCanCreateSpace(
            from: self,
            currentCount: tabManager.containers.count
        ) { [weak self] in
            guard let self else { return }
            let template = ContainerTemplate.facebook
            let existingNames = self.tabManager.containers.map(\.name)
            let name = self.tabManager.uniqueAccountName(
                base: template.suggestedName(existingNames: existingNames)
            )
            let draft = template.makeContainer(
                name: name,
                sortIndex: self.tabManager.containers.count,
                colorIndex: self.tabManager.containers.count % AccountColor.palette.count
            )
            guard let created = self.tabManager.addContainer(draft) else {
                Toast.show("Could not create space", from: self)
                return
            }
            self.switchToAccountWithFeedback(created.id, subtitle: "Opening Facebook Web…")
            if let homeURL = template.homeURL {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    self.navigate(to: homeURL)
                }
            }
        }
    }

    func accountSwitcher(_ controller: AccountSwitcherViewController, didRequestCompare leftID: UUID, rightID: UUID) {
        controller.dismiss(animated: true) { [weak self] in
            self?.presentDualAccountCompare(leftID: leftID, rightID: rightID)
        }
    }
}

extension BrowserViewController: ContainerManageViewControllerDelegate {
    func containerManageDidChange() {
        refreshAccountChip()
        if let tab = tabManager.selectedTab, tab.isNewTabPage, !tab.isIncognito {
            showNewTab(for: tab)
        }
    }
}

extension BrowserViewController: ContainerEditViewControllerDelegate {
    func containerEditDidSave(_ container: BrowserContainer, isNew: Bool) {
        if isNew {
            guard let created = tabManager.addContainer(container) else {
                Toast.show("Could not save. Choose a unique non-empty name.", from: self)
                return
            }
            switchToAccountWithFeedback(created.id, subtitle: "Space created")
        } else {
            guard tabManager.updateContainer(container) else {
                Toast.show("Could not save. Choose a unique non-empty name.", from: self)
                return
            }
            refreshAccountChip()
        }
    }
}
