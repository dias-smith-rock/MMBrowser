import Foundation
import FirebaseAnalytics

/// Product analytics facade (Firebase Analytics). Collection follows `AppSettings.shareDiagnostics`
/// and ATT for advertising-identifier access. DEBUG probes stay console-only.
enum AppAnalytics {

    // MARK: - Event names (snake_case, ≤40 chars)

    enum Event {
        static let appOpen = AnalyticsEventAppOpen
        static let screenView = AnalyticsEventScreenView

        static let tabOpen = "tab_open"
        static let tabClose = "tab_close"
        static let pageLoad = "page_load"
        static let navigationError = "navigation_error"
        static let search = "search"
        static let spaceSwitch = "space_switch"
        static let settingsToggle = "settings_toggle"
        static let defaultBrowserTap = "default_browser_tap"
        static let externalOpen = "external_open"
        static let onboardingComplete = "onboarding_complete"
        static let tipShown = "tip_shown"
        static let reviewPrompt = "review_prompt"
        static let bookmarkAdd = "bookmark_add"
        static let downloadStart = "download_start"
        static let clearData = "clear_data"
        static let pipEnter = "pip_enter"
        static let pipResult = "pip_result"
        static let paywallShow = "paywall_show"
        static let purchaseStart = "purchase_start"
        static let purchaseSuccess = "purchase_success"
        static let purchaseFail = "purchase_fail"
        static let restore = "restore"

        /// Address-bar history suggestion selected.
        static let addressSuggestTap = "address_suggest_tap"
        /// Web Editor enter / exit pick mode.
        static let webEditorEnter = "web_editor_enter"
        static let webEditorExit = "web_editor_exit"
        /// Web Editor delete / edit / reset / open rules list.
        static let webEditorAction = "web_editor_action"
        /// Fullscreen player controls lock toggle.
        static let fullscreenLock = "fullscreen_lock"
        /// Custom player sleep timer set / off / fired.
        static let sleepTimer = "sleep_timer"
        /// Home button from a page, or Back restoring that page.
        static let homeNav = "home_nav"

        /// Creating a Space (after success).
        static let spaceCreate = "space_create"
        /// Split View open / keep / close.
        static let splitView = "split_view"
        /// Address-bar shield → Privacy report sheet.
        static let privacyReport = "privacy_report"
        /// Discrete product tools not covered by a dedicated event (screenshot, erase, …).
        static let featureUse = "feature_use"
        /// App Lock / Space Lock setup or unlock outcomes.
        static let lockAction = "lock_action"
        /// Watch Later and Reading List saves, including offline video results.
        static let librarySave = "library_save"
    }

    // MARK: - Parameter keys

    enum Param {
        static let source = "source"
        static let host = "host"
        static let pathBucket = "path_bucket"
        static let scheme = "scheme"
        static let incognito = "incognito"
        static let engine = "engine"
        static let spaceName = "space_name"
        static let setting = "setting"
        static let enabled = "enabled"
        static let value = "value"
        static let format = "format"
        static let kind = "kind"
        static let tipID = "tip_id"
        static let success = "success"
        static let reason = "reason"
        static let errorDomain = "error_domain"
        static let errorCode = "error_code"
        static let status = "status"
        static let tabCount = "tab_count"
        static let mediaKind = "media_kind"
        static let productID = "product_id"
        static let action = "action"
        static let scope = "scope"
        static let locked = "locked"
        static let count = "count"
        static let minutes = "minutes"
        static let spaceCount = "space_count"
        static let feature = "feature"
        static let blocked = "blocked"
    }

    // MARK: - Core helpers

    static func logAppOpen() {
        log(Event.appOpen, parameters: nil)
    }

    static func logScreen(_ name: String, class className: String? = nil) {
        var params: [String: Any] = [AnalyticsParameterScreenName: sanitize(name, limit: 100)]
        if let className {
            params[AnalyticsParameterScreenClass] = sanitize(className, limit: 100)
        }
        log(Event.screenView, parameters: params)
    }

    /// Generic escape hatch — prefer typed helpers below.
    static func logEvent(_ name: String, parameters: [String: Any]? = nil) {
        log(name, parameters: parameters)
    }

    // MARK: - Browser journeys

    static func logTabOpen(source: String, incognito: Bool, tabCount: Int) {
        log(Event.tabOpen, parameters: [
            Param.source: sanitize(source),
            Param.incognito: incognito,
            Param.tabCount: min(tabCount, 100)
        ])
    }

    static func logTabClose(source: String, incognito: Bool, tabCount: Int) {
        log(Event.tabClose, parameters: [
            Param.source: sanitize(source),
            Param.incognito: incognito,
            Param.tabCount: min(tabCount, 100)
        ])
    }

    /// Throttled page load — host + coarse path only (no query / fragments).
    static func logPageLoad(url: URL?, incognito: Bool, source: String = "webview") {
        guard let url else { return }
        let host = privacyHost(url)
        let key = "page_load|\(host)|\(incognito)"
        guard Throttle.allow(key, interval: 2.0) else { return }
        var params: [String: Any] = [
            Param.host: host,
            Param.incognito: incognito,
            Param.source: sanitize(source),
            Param.scheme: sanitize(url.scheme ?? "unknown", limit: 16)
        ]
        if let bucket = privacyPathBucket(url) {
            params[Param.pathBucket] = bucket
        }
        log(Event.pageLoad, parameters: params)
    }

    static func logNavigationError(url: URL?, domain: String, code: Int) {
        let host = privacyHost(url)
        let key = "nav_err|\(host)|\(domain)|\(code)"
        guard Throttle.allow(key, interval: 5.0) else { return }
        log(Event.navigationError, parameters: [
            Param.host: host,
            Param.errorDomain: sanitize(domain, limit: 40),
            Param.errorCode: code
        ])
    }

    /// Search query text is never logged — only the engine id.
    static func logSearch(engineID: String, source: String = "address_bar") {
        log(Event.search, parameters: [
            Param.engine: sanitize(engineID),
            Param.source: sanitize(source)
        ])
    }

    static func logSpaceSwitch(spaceName: String, source: String, spaceCount: Int? = nil) {
        var params: [String: Any] = [
            Param.spaceName: sanitize(spaceName),
            Param.source: sanitize(source)
        ]
        if let spaceCount {
            params[Param.spaceCount] = min(max(spaceCount, 0), 50)
        }
        log(Event.spaceSwitch, parameters: params)
    }

    static func logSpaceCreate(spaceCount: Int, source: String) {
        log(Event.spaceCreate, parameters: [
            Param.spaceCount: min(max(spaceCount, 0), 50),
            Param.source: sanitize(source)
        ])
    }

    /// - Parameter action: `open` | `keep` | `close`.
    static func logSplitView(action: String, spaceCount: Int) {
        log(Event.splitView, parameters: [
            Param.action: sanitize(action, limit: 16),
            Param.spaceCount: min(max(spaceCount, 0), 50)
        ])
    }

    static func logPrivacyReport(host: String?, blockedCount: Int?, protectionOn: Bool) {
        var params: [String: Any] = [
            Param.host: sanitize(host ?? "unknown"),
            Param.enabled: protectionOn
        ]
        if let blockedCount {
            params[Param.blocked] = min(max(blockedCount, 0), 10_000)
        }
        log(Event.privacyReport, parameters: params)
    }

    /// - Parameter feature: short id e.g. `long_screenshot`, `erase`, `downloads`, `private_tab`.
    static func logFeatureUse(feature: String, source: String = "menu", host: String? = nil) {
        var params: [String: Any] = [
            Param.feature: sanitize(feature, limit: 40),
            Param.source: sanitize(source)
        ]
        if let host {
            params[Param.host] = sanitize(host)
        }
        log(Event.featureUse, parameters: params)
    }

    /// - Parameter library: `watch_later` | `reading_list`.
    /// - Parameter action: `add` | `already` | `pip_save` | `video_ready` | `video_failed`.
    static func logLibrarySave(library: String, action: String, host: String?) {
        log(Event.librarySave, parameters: [
            Param.kind: sanitize(library, limit: 24),
            Param.action: sanitize(action, limit: 24),
            Param.host: sanitize(host ?? "unknown")
        ])
    }

    /// - Parameter action: `app_lock_enable` | `app_lock_disable` | `app_lock_unlock` |
    ///   `space_lock_setup` | `space_lock_unlock` | `space_lock_remove` | `second_lock_unlock`.
    static func logLockAction(action: String, success: Bool = true) {
        log(Event.lockAction, parameters: [
            Param.action: sanitize(action, limit: 32),
            Param.success: success
        ])
    }

    /// Back-compat wrapper used by older call sites.
    static func logAccountSwitch(accountName: String) {
        logSpaceSwitch(spaceName: accountName, source: "chip")
    }

    static func logSettingsToggle(setting: String, enabled: Bool) {
        log(Event.settingsToggle, parameters: [
            Param.setting: sanitize(setting),
            Param.enabled: enabled
        ])
    }

    static func logSettingsChange(setting: String, value: String) {
        log(Event.settingsToggle, parameters: [
            Param.setting: sanitize(setting),
            Param.value: sanitize(value)
        ])
    }

    static func logDefaultBrowserTap(source: String) {
        log(Event.defaultBrowserTap, parameters: [
            Param.source: sanitize(source)
        ])
    }

    static func logExternalOpen(url: URL?) {
        log(Event.externalOpen, parameters: [
            Param.host: privacyHost(url),
            Param.scheme: sanitize(url?.scheme ?? "unknown", limit: 16)
        ])
    }

    static func logOnboardingComplete() {
        log(Event.onboardingComplete, parameters: nil)
    }

    static func logTipShown(tipID: String) {
        log(Event.tipShown, parameters: [
            Param.tipID: sanitize(tipID)
        ])
    }

    static func logReviewPrompt(trigger: String) {
        log(Event.reviewPrompt, parameters: [
            Param.source: sanitize(trigger)
        ])
    }

    static func logBookmarkAdd(host: String?) {
        log(Event.bookmarkAdd, parameters: [
            Param.host: sanitize(host ?? "unknown")
        ])
    }

    static func logDownloadStart(mediaKind: String, host: String?) {
        log(Event.downloadStart, parameters: [
            Param.mediaKind: sanitize(mediaKind),
            Param.host: sanitize(host ?? "unknown")
        ])
    }

    static func logClearData(kinds: [String]) {
        log(Event.clearData, parameters: [
            Param.kind: sanitize(kinds.sorted().joined(separator: ","), limit: 100)
        ])
    }

    static func logPipEnter(source: String, host: String?) {
        log(Event.pipEnter, parameters: [
            Param.source: sanitize(source),
            Param.host: sanitize(host ?? "unknown")
        ])
    }

    static func logPipResult(source: String, success: Bool, host: String?, reason: String? = nil) {
        var params: [String: Any] = [
            Param.source: sanitize(source),
            Param.success: success,
            Param.host: sanitize(host ?? "unknown")
        ]
        if let reason {
            params[Param.reason] = sanitize(reason)
        }
        log(Event.pipResult, parameters: params)
    }

    static func logPaywallShow(source: String) {
        log(Event.paywallShow, parameters: [
            Param.source: sanitize(source)
        ])
    }

    static func logPurchaseStart(productID: String, source: String) {
        log(Event.purchaseStart, parameters: [
            Param.productID: sanitize(productID),
            Param.source: sanitize(source)
        ])
    }

    static func logPurchaseSuccess(productID: String, source: String) {
        log(Event.purchaseSuccess, parameters: [
            Param.productID: sanitize(productID),
            Param.source: sanitize(source)
        ])
    }

    static func logPurchaseFail(productID: String, source: String, reason: String) {
        log(Event.purchaseFail, parameters: [
            Param.productID: sanitize(productID),
            Param.source: sanitize(source),
            Param.reason: sanitize(reason)
        ])
    }

    static func logRestore(success: Bool, source: String) {
        log(Event.restore, parameters: [
            Param.success: success,
            Param.source: sanitize(source)
        ])
    }

    // MARK: - Newer product surfaces

    static func logAddressSuggestTap(host: String?, source: String = "address_bar") {
        log(Event.addressSuggestTap, parameters: [
            Param.host: sanitize(host ?? "unknown"),
            Param.source: sanitize(source)
        ])
    }

    /// - Parameter scope: `site` or `page`.
    static func logWebEditorEnter(scope: String, host: String?) {
        log(Event.webEditorEnter, parameters: [
            Param.scope: sanitize(scope, limit: 16),
            Param.host: sanitize(host ?? "unknown")
        ])
    }

    static func logWebEditorExit(host: String?) {
        log(Event.webEditorExit, parameters: [
            Param.host: sanitize(host ?? "unknown")
        ])
    }

    /// - Parameter action: `delete` | `edit` | `reset` | `rules` | `rules_clear` | `rules_delete`.
    /// - Parameter scope: `site` | `page` | `session` when relevant.
    static func logWebEditorAction(
        action: String,
        scope: String? = nil,
        host: String? = nil,
        count: Int? = nil
    ) {
        var params: [String: Any] = [
            Param.action: sanitize(action, limit: 24),
            Param.host: sanitize(host ?? "unknown")
        ]
        if let scope {
            params[Param.scope] = sanitize(scope, limit: 16)
        }
        if let count {
            params[Param.count] = min(max(count, 0), 500)
        }
        log(Event.webEditorAction, parameters: params)
    }

    static func logFullscreenLock(locked: Bool, host: String? = nil) {
        log(Event.fullscreenLock, parameters: [
            Param.locked: locked,
            Param.host: sanitize(host ?? "unknown")
        ])
    }

    /// - Parameter action: `set` | `off` | `fired`.
    static func logSleepTimer(action: String, minutes: Int? = nil, host: String? = nil) {
        var params: [String: Any] = [
            Param.action: sanitize(action, limit: 16),
            Param.host: sanitize(host ?? "unknown")
        ]
        if let minutes {
            params[Param.minutes] = min(max(minutes, 1), 24 * 60)
        }
        log(Event.sleepTimer, parameters: params)
    }

    /// - Parameter action: `home_from_page` | `back_to_page`.
    static func logHomeNav(action: String, host: String? = nil) {
        log(Event.homeNav, parameters: [
            Param.action: sanitize(action, limit: 24),
            Param.host: sanitize(host ?? "unknown")
        ])
    }

    // MARK: - Privacy / sanitization

    /// Host only; strips leading `www.`. Never returns query or userinfo.
    static func privacyHost(_ url: URL?) -> String {
        guard let host = url?.host?.lowercased(), !host.isEmpty else { return "unknown" }
        if host.hasPrefix("www.") {
            return sanitize(String(host.dropFirst(4)))
        }
        return sanitize(host)
    }

    /// Coarse first path segment for high-traffic sites (e.g. `/watch`, `/shorts`).
    static func privacyPathBucket(_ url: URL?) -> String? {
        guard let url, let host = url.host?.lowercased() else { return nil }
        let path = url.path.lowercased()
        guard !path.isEmpty, path != "/" else { return nil }

        if host.contains("youtube.com") || host == "youtu.be" {
            if path.hasPrefix("/watch") { return "watch" }
            if path.hasPrefix("/shorts") { return "shorts" }
            if path.hasPrefix("/results") { return "results" }
            if path.hasPrefix("/channel") || path.hasPrefix("/@") { return "channel" }
            if path.hasPrefix("/playlist") { return "playlist" }
            return "other"
        }
        if host == "x.com" || host.hasSuffix(".x.com") || host.contains("twitter.com") {
            if path.hasPrefix("/i/") { return "i" }
            if path.hasPrefix("/search") { return "search" }
            if path.hasPrefix("/home") { return "home" }
            if path.split(separator: "/").count == 1 { return "profile" }
            return "other"
        }
        // Generic: first segment only (no ids beyond a short allowlist).
        let segment = path.split(separator: "/").first.map(String.init) ?? ""
        guard !segment.isEmpty, segment.count <= 24, !segment.contains("@") else { return "other" }
        if segment.allSatisfy({ $0.isNumber || $0 == "-" }) { return "id" }
        return sanitize(segment, limit: 24)
    }

    // MARK: - Internals

    private static func log(_ name: String, parameters: [String: Any]?) {
        guard Gate.isReady else { return }
        let trimmedName = String(name.prefix(40))
        guard let parameters else {
            Analytics.logEvent(trimmedName, parameters: nil)
            return
        }
        var safe: [String: Any] = [:]
        safe.reserveCapacity(min(parameters.count, 25))
        for (key, value) in parameters {
            guard safe.count < 25 else { break }
            let k = String(key.prefix(40))
            switch value {
            case let s as String:
                safe[k] = String(s.prefix(100))
            case let b as Bool:
                safe[k] = b
            case let i as Int:
                safe[k] = i
            case let i64 as Int64:
                safe[k] = i64
            case let d as Double:
                safe[k] = d
            case let n as NSNumber:
                safe[k] = n
            default:
                safe[k] = String(describing: value).prefix(100)
            }
        }
        Analytics.logEvent(trimmedName, parameters: safe)
    }

    private static func sanitize(_ value: String, limit: Int = 40) -> String {
        let trimmed = value
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "unknown" }
        return String(trimmed.prefix(limit))
    }

    private enum Gate {
        static var isReady: Bool {
            FirebaseBootstrap.isConfigured && AppSettings.shareDiagnostics
        }
    }

    /// In-process debounce for high-churn events (SPA redirects, error storms).
    private enum Throttle {
        private static var lastFire: [String: CFAbsoluteTime] = [:]
        private static let lock = NSLock()

        static func allow(_ key: String, interval: CFAbsoluteTime) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            let now = CFAbsoluteTimeGetCurrent()
            if let previous = lastFire[key], now - previous < interval {
                return false
            }
            lastFire[key] = now
            // Bound memory for long sessions.
            if lastFire.count > 200 {
                let cutoff = now - 60
                lastFire = lastFire.filter { $0.value >= cutoff }
            }
            return true
        }
    }
}
