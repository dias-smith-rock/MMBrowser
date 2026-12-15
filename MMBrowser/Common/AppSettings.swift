import Foundation
import UIKit

/// Gate for “set as default browser”.
/// Apple granted `com.apple.developer.web-browser` for `com.goodcraft.browser` (iOS).
/// The Mac bundle (`com.goodcraft.browser-mac`) does not have this entitlement.
enum DefaultBrowserFeature {
    static var isEnabled: Bool { !MacMVPFlags.isMacCatalyst }

    /// Alert, menu card, and home banner. Hidden once the system says this app is the default browser.
    static var shouldShowSetDefaultPrompt: Bool {
        isEnabled && !isCurrentDefaultBrowser
    }

    private static let cacheKey = "defaultBrowser.knownDefault"
    private static let retryAfterKey = "defaultBrowser.statusRetryAfter"

    /// Last answer from the system, refreshed when the rate limit allows.
    static var isCurrentDefaultBrowser: Bool {
        refreshStatusIfNeeded()
        return UserDefaults.standard.bool(forKey: cacheKey)
    }

    static func refreshStatusIfNeeded() {
        guard isEnabled else { return }
        #if !targetEnvironment(macCatalyst)
        guard #available(iOS 18.2, *) else { return }
        let defaults = UserDefaults.standard
        if let retryAfter = defaults.object(forKey: retryAfterKey) as? Date, Date() < retryAfter {
            return
        }
        do {
            let isDefault = try UIApplication.shared.isDefault(.webBrowser)
            defaults.set(isDefault, forKey: cacheKey)
            defaults.removeObject(forKey: retryAfterKey)
        } catch {
            let ns = error as NSError
            let retry = ns.userInfo[UIApplication.CategoryDefaultError.retryAvailableDateErrorKey] as? Date
            defaults.set(retry ?? Date().addingTimeInterval(60 * 60), forKey: retryAfterKey)
        }
        #endif
    }
}

enum AppSettings {
    private static let d = UserDefaults.standard

    /// In-app UI language. `.system` follows the device language when supported.
    static var appLanguage: AppLanguage {
        get {
            let raw = d.string(forKey: "app.language") ?? AppLanguage.system.rawValue
            return AppLanguage(rawValue: raw) ?? .system
        }
        set { d.set(newValue.rawValue, forKey: "app.language") }
    }

    static var trackerProtectionEnabled: Bool {
        get { d.object(forKey: "tp.enabled") == nil ? true : d.bool(forKey: "tp.enabled") }
        set { d.set(newValue, forKey: "tp.enabled"); NotificationCenter.default.post(name: .trackerProtectionChanged, object: nil) }
    }

    /// When true, inject a DOM counter for the address-bar shield badge. Default off (CPU-heavy).
    static var accurateBlockCountEnabled: Bool {
        get { d.bool(forKey: "tp.accurateBlockCount") }
        set {
            d.set(newValue, forKey: "tp.accurateBlockCount")
            NotificationCenter.default.post(name: .accurateBlockCountChanged, object: nil)
        }
    }

    static var hideShortsEnabled: Bool {
        get { d.object(forKey: "shorts.hide") == nil ? true : d.bool(forKey: "shorts.hide") }
        set {
            d.set(newValue, forKey: "shorts.hide")
            NotificationCenter.default.post(name: .shortsFocusChanged, object: nil)
        }
    }

    static var youtubeAdShieldEnabled: Bool {
        get { d.object(forKey: "yt.adshield") == nil ? true : d.bool(forKey: "yt.adshield") }
        set {
            d.set(newValue, forKey: "yt.adshield")
            NotificationCenter.default.post(name: .youtubeAdShieldChanged, object: nil)
        }
    }

    /// Resolve YouTube watch/Shorts streams and play online in the built-in AV player (no file cache).
    static var youtubeNativePlayerEnabled: Bool {
        get { d.object(forKey: "yt.nativePlayer") == nil ? true : d.bool(forKey: "yt.nativePlayer") }
        set {
            d.set(newValue, forKey: "yt.nativePlayer")
            NotificationCenter.default.post(name: .youtubeNativePlayerChanged, object: nil)
        }
    }

    /// Play X/Twitter videos in the built-in AV player when a stream URL is discovered (online only).
    static var xNativePlayerEnabled: Bool {
        get { d.object(forKey: "x.nativePlayer") == nil ? true : d.bool(forKey: "x.nativePlayer") }
        set {
            d.set(newValue, forKey: "x.nativePlayer")
            NotificationCenter.default.post(name: .xNativePlayerChanged, object: nil)
        }
    }

    /// Hide Facebook feed Sponsored / 「赞助内容」 posts (best-effort DOM filter). Default on.
    static var facebookSponsoredFilterEnabled: Bool {
        get { d.object(forKey: "fb.sponsoredFilter") == nil ? true : d.bool(forKey: "fb.sponsoredFilter") }
        set {
            d.set(newValue, forKey: "fb.sponsoredFilter")
            NotificationCenter.default.post(name: .facebookSponsoredFilterChanged, object: nil)
        }
    }

    static var backgroundAudioEnabled: Bool {
        get { d.object(forKey: "media.bgAudio") == nil ? true : d.bool(forKey: "media.bgAudio") }
        set {
            d.set(newValue, forKey: "media.bgAudio")
            NotificationCenter.default.post(name: .mediaPlaybackSettingsChanged, object: nil)
        }
    }

    static var pictureInPictureEnabled: Bool {
        get { d.object(forKey: "media.pip") == nil ? true : d.bool(forKey: "media.pip") }
        set {
            d.set(newValue, forKey: "media.pip")
            if !newValue { stickyPictureInPicture = false }
            NotificationCenter.default.post(name: .mediaPlaybackSettingsChanged, object: nil)
        }
    }

    /// When true, newly loaded pages with video should auto-enter Picture in Picture.
    static var stickyPictureInPicture: Bool {
        get { d.bool(forKey: "media.pip.sticky") }
        set { d.set(newValue, forKey: "media.pip.sticky") }
    }

    /// Default on — Zero-trust-inspired isolation prefers HTTPS-only navigation.
    static var httpsOnly: Bool {
        get { d.object(forKey: "https.only") == nil ? true : d.bool(forKey: "https.only") }
        set { d.set(newValue, forKey: "https.only") }
    }

    /// Sec-GPC / navigator.globalPrivacyControl. Default on for new installs.
    static var globalPrivacyControlEnabled: Bool {
        get { d.object(forKey: "gpc.enabled") == nil ? true : d.bool(forKey: "gpc.enabled") }
        set {
            d.set(newValue, forKey: "gpc.enabled")
            NotificationCenter.default.post(name: .globalPrivacyControlChanged, object: nil)
        }
    }

    static var noImagesEnabled: Bool {
        get { d.bool(forKey: "no.images.enabled") }
        set {
            d.set(newValue, forKey: "no.images.enabled")
            if !newValue { d.set(false, forKey: "no.images.aggressive") }
            NotificationCenter.default.post(name: .noImagesChanged, object: nil)
        }
    }

    /// When true, No Images script also runs in iframes (heavier). Default off = main frame only.
    static var aggressiveNoImagesEnabled: Bool {
        get { d.bool(forKey: "no.images.aggressive") }
        set {
            d.set(newValue, forKey: "no.images.aggressive")
            NotificationCenter.default.post(name: .noImagesChanged, object: nil)
        }
    }

    /// Crashlytics + Analytics. Default on, matching the previous always-on Firebase setup.
    /// Crash / usage analytics. Default **off** so “no tracking by default” matches product claims.
    /// Existing installs that already toggled keep their stored value.
    static var shareDiagnostics: Bool {
        get { d.object(forKey: "privacy.shareDiagnostics") == nil ? false : d.bool(forKey: "privacy.shareDiagnostics") }
        set {
            d.set(newValue, forKey: "privacy.shareDiagnostics")
            NotificationCenter.default.post(name: .shareDiagnosticsChanged, object: nil)
        }
    }

    static var didShowSearchPrivacyPrompt: Bool {
        get { d.bool(forKey: "search.privacyPrompt.done") }
        set { d.set(newValue, forKey: "search.privacyPrompt.done") }
    }

    static var didShowDefaultBrowserPrompt: Bool {
        get { d.bool(forKey: "defaultBrowser.prompt.done") }
        set { d.set(newValue, forKey: "defaultBrowser.prompt.done") }
    }

    static var searchEngineID: String {
        get { d.string(forKey: "search.engine") ?? SearchEngine.youTube.id }
        set { d.set(newValue, forKey: "search.engine") }
    }

    static var homeWallpaperIndex: Int {
        get { d.integer(forKey: "home.wallpaper") }
        set { d.set(newValue, forKey: "home.wallpaper"); NotificationCenter.default.post(name: .homeSettingsChanged, object: nil) }
    }

    /// `HomeWallpaper.FitMode.rawValue` — Fit / Tile / Stretch / Fill.
    static var homeWallpaperFitMode: Int {
        get {
            if d.object(forKey: "home.wallpaper.fitMode") == nil {
                return HomeWallpaper.FitMode.fill.rawValue
            }
            return d.integer(forKey: "home.wallpaper.fitMode")
        }
        set {
            d.set(newValue, forKey: "home.wallpaper.fitMode")
            NotificationCenter.default.post(name: .homeSettingsChanged, object: nil)
        }
    }

    /// Dark overlay strength over wallpaper photos (0…0.8). Default 0.40.
    static var homeWallpaperOverlayOpacity: Double {
        get {
            if d.object(forKey: "home.wallpaper.overlay") == nil { return 0.40 }
            return min(max(d.double(forKey: "home.wallpaper.overlay"), 0), 0.8)
        }
        set { setHomeWallpaperOverlayOpacity(newValue, notify: true) }
    }

    static func setHomeWallpaperOverlayOpacity(_ value: Double, notify: Bool) {
        d.set(min(max(value, 0), 0.8), forKey: "home.wallpaper.overlay")
        if notify {
            NotificationCenter.default.post(name: .homeSettingsChanged, object: nil)
        }
    }

    static var themePackID: String {
        get { d.string(forKey: "theme.pack.id") ?? "default" }
        set { d.set(newValue, forKey: "theme.pack.id") }
    }

    static var didShowOnboarding: Bool {
        get { d.bool(forKey: "onboarding.done") }
        set { d.set(newValue, forKey: "onboarding.done") }
    }

    /// First process launch time (persisted). Used for new-user ad-free window.
    static var firstLaunchDate: Date {
        if let stored = d.object(forKey: "app.firstLaunchDate") as? Date {
            return stored
        }
        let now = Date()
        // Upgrading installs: don't grant a fresh ad-free window.
        if looksLikeExistingInstall {
            let past = now.addingTimeInterval(-4 * 24 * 60 * 60)
            d.set(past, forKey: "app.firstLaunchDate")
            return past
        }
        d.set(now, forKey: "app.firstLaunchDate")
        return now
    }

    /// Records install/first-open if missing. Safe to call every launch.
    static func recordFirstLaunchIfNeeded() {
        _ = firstLaunchDate
        migrateFeatureHighlightsForPreexistingUsersIfNeeded()
        migrateTabPreviewsDefaultOnIfNeeded()
    }

    /// Upgrades that already finished first-run before Highlights shipped should never see the sheet.
    /// Fresh installs still have `onboarding.done == false` here, so they remain eligible.
    private static func migrateFeatureHighlightsForPreexistingUsersIfNeeded() {
        let key = "onboarding.featureHighlights.migratedV1"
        guard d.object(forKey: key) == nil else { return }
        d.set(true, forKey: key)
        guard d.bool(forKey: "onboarding.done") else { return }
        d.set(true, forKey: "onboarding.featureHighlights.v1")
        d.set(true, forKey: "tip.adsDiscovery.done")
        d.set(true, forKey: "tip.backgroundAudio.done")
    }

    /// Tab previews are on unless the user turns them off. Clear a stored off value once
    /// so installs that already saved `false` pick up that default.
    private static func migrateTabPreviewsDefaultOnIfNeeded() {
        let migratedKey = "clear.showTabPreviews.defaultOn.v1"
        guard d.object(forKey: migratedKey) == nil else { return }
        d.set(true, forKey: migratedKey)
        let key = "clear.showTabPreviews"
        if d.object(forKey: key) != nil, d.bool(forKey: key) == false {
            d.removeObject(forKey: key)
        }
    }

    /// NTP account hero subtitle — shown for the first 7 days after install.
    static var showsNewTabAccountHeroSubtitle: Bool {
        Date().timeIntervalSince(firstLaunchDate) < 7 * 24 * 60 * 60
    }

    private static var looksLikeExistingInstall: Bool {
        d.object(forKey: "onboarding.done") != nil
            || d.object(forKey: "tp.enabled") != nil
            || d.object(forKey: "theme.pack.id") != nil
            || d.object(forKey: "tip.addressBarSwipe.done") != nil
    }

    /// One-time coach mark: swipe address bar to switch tabs.
    static var didShowAddressBarSwipeTip: Bool {
        get { d.bool(forKey: "tip.addressBarSwipe.done") }
        set { d.set(newValue, forKey: "tip.addressBarSwipe.done") }
    }

    /// Hours a new Web Editor rule stays in effect. `nil` means until the user removes it.
    static var webEditorLifetimeHours: Int? {
        get {
            let hours = d.integer(forKey: "webEditor.lifetimeHours")
            return hours > 0 ? hours : nil
        }
        set {
            if let newValue, newValue > 0 {
                d.set(newValue, forKey: "webEditor.lifetimeHours")
            } else {
                d.removeObject(forKey: "webEditor.lifetimeHours")
            }
        }
    }

    /// One-time animation: swipe the floating player to either screen edge to hide it.
    static var didShowFloatingDockGuide: Bool {
        get { d.bool(forKey: "tip.floatingDock.done") }
        set { d.set(newValue, forKey: "tip.floatingDock.done") }
    }

    /// One-time Feature Highlights sheet after first-run Spaces intro (**new users only**).
    static var didShowFeatureHighlights: Bool {
        get { d.bool(forKey: "onboarding.featureHighlights.v1") }
        set { d.set(newValue, forKey: "onboarding.featureHighlights.v1") }
    }

    /// Post-highlights discovery toast: ads / pop-up blocking.
    static var didShowAdsDiscoveryTip: Bool {
        get { d.bool(forKey: "tip.adsDiscovery.done") }
        set { d.set(newValue, forKey: "tip.adsDiscovery.done") }
    }

    /// Post-highlights discovery toast: background audio / lock-screen play.
    static var didShowBackgroundAudioTip: Bool {
        get { d.bool(forKey: "tip.backgroundAudio.done") }
        set { d.set(newValue, forKey: "tip.backgroundAudio.done") }
    }

    /// One-time toast after first Hide Toolbar → chrome bubble collapse.
    static var didShowImmersiveBrowsingTip: Bool {
        get { d.bool(forKey: "tip.immersiveBrowsing.done") }
        set { d.set(newValue, forKey: "tip.immersiveBrowsing.done") }
    }

    /// Default Deny — privacy browser does not expose GPS-like location unless user opts in.
    static var locationPrivacyMode: LocationPrivacyMode {
        get {
            LocationPrivacyMode(rawValue: d.string(forKey: "location.mode") ?? "") ?? .deny
        }
        set { d.set(newValue.rawValue, forKey: "location.mode") }
    }

    static var spoofPresetID: String {
        get { d.string(forKey: "location.spoof.preset") ?? SpoofLocationPreset.all[0].id }
        set { d.set(newValue, forKey: "location.spoof.preset") }
    }

    static var spoofLatitude: Double {
        get {
            if d.object(forKey: "location.spoof.lat") == nil {
                return SpoofLocationPreset.all[0].latitude
            }
            return d.double(forKey: "location.spoof.lat")
        }
        set { d.set(newValue, forKey: "location.spoof.lat") }
    }

    static var spoofLongitude: Double {
        get {
            if d.object(forKey: "location.spoof.lon") == nil {
                return SpoofLocationPreset.all[0].longitude
            }
            return d.double(forKey: "location.spoof.lon")
        }
        set { d.set(newValue, forKey: "location.spoof.lon") }
    }

    static var spoofTimeZoneIdentifier: String {
        get { d.string(forKey: "location.spoof.tz") ?? SpoofLocationPreset.all[0].timeZoneIdentifier }
        set { d.set(newValue, forKey: "location.spoof.tz") }
    }

    static var locationSummary: String {
        switch locationPrivacyMode {
        case .deny: return "Deny".l10n
        case .ask: return "Current Location".l10n
        case .spoof:
            if let preset = SpoofLocationPreset.all.first(where: { $0.id == spoofPresetID }) {
                return "\("Spoof".l10n) · \(preset.name)"
            }
            return String(format: "\("Spoof".l10n) · %.2f, %.2f", spoofLatitude, spoofLongitude)
        }
    }

    // MARK: - Clear Option (auto-clear on exit).
    // Cache, cookies, history, local storage, and close-tabs default on. Turn a switch off to keep that data.

    private static func setClearOption(_ value: Bool, forKey key: String) {
        d.set(value, forKey: key)
        // Ensure the choice survives force-quit / crash immediately after toggling.
        d.synchronize()
        NotificationCenter.default.post(name: .clearOptionSettingsChanged, object: nil)
    }

    /// Default off — keeps multi-account Spaces signed in across launches.
    static var autoClearCache: Bool {
        get { d.object(forKey: "clear.auto.cache") == nil ? false : d.bool(forKey: "clear.auto.cache") }
        set { setClearOption(newValue, forKey: "clear.auto.cache") }
    }

    /// Default off — so WhatsApp / Facebook / other Space logins survive leaving the app.
    static var autoClearCookies: Bool {
        get { d.object(forKey: "clear.auto.cookies") == nil ? false : d.bool(forKey: "clear.auto.cookies") }
        set { setClearOption(newValue, forKey: "clear.auto.cookies") }
    }

    /// When true, browsing history is cleared when leaving the app / on next launch.
    /// History is still recorded during the current session. Default off (keep Space history).
    static var autoClearHistory: Bool {
        get { d.object(forKey: "clear.auto.history") == nil ? false : d.bool(forKey: "clear.auto.history") }
        set { setClearOption(newValue, forKey: "clear.auto.history") }
    }

    /// Default off. WhatsApp Web and many sites keep sessions in IndexedDB / localStorage.
    static var autoClearLocalStorage: Bool {
        get { d.object(forKey: "clear.auto.localStorage") == nil ? false : d.bool(forKey: "clear.auto.localStorage") }
        set { setClearOption(newValue, forKey: "clear.auto.localStorage") }
    }

    static var clearOptionSummary: String {
        let on = [autoClearCache, autoClearCookies, autoClearHistory, autoClearLocalStorage].filter { $0 }.count
        var parts: [String] = []
        if on == 0 { parts.append("Clear off".l10n) }
        else if on == 4 { parts.append("Clear all".l10n) }
        else { parts.append(AppL10n.format("Clear %d/4", on)) }
        if closeAllTabsOnExit { parts.append("Close tabs".l10n) }
        return parts.joined(separator: " · ")
    }

    /// Close every tab when leaving the app (leave one fresh New Tab). Default off so Space tabs stay open.
    static var closeAllTabsOnExit: Bool {
        get { d.object(forKey: "clear.closeTabsOnExit") == nil ? false : d.bool(forKey: "clear.closeTabsOnExit") }
        set { setClearOption(newValue, forKey: "clear.closeTabsOnExit") }
    }

    /// Show tab card webpage snapshots. Default on.
    static var showTabsPreviewImages: Bool {
        get { d.object(forKey: "clear.showTabPreviews") == nil ? true : d.bool(forKey: "clear.showTabPreviews") }
        set { setClearOption(newValue, forKey: "clear.showTabPreviews") }
    }

    /// How many recently used webpage tabs keep a live `WKWebView` (LRU). Default 3.
    /// Older tabs stay in the switcher but unload until reopened. Range 1…8.
    static var activeBackgroundTabLimit: Int {
        get {
            guard d.object(forKey: "tabs.activeBackgroundLimit") != nil else { return 3 }
            return min(max(d.integer(forKey: "tabs.activeBackgroundLimit"), 1), 8)
        }
        set {
            let capped = min(max(newValue, 1), 8)
            d.set(capped, forKey: "tabs.activeBackgroundLimit")
            d.synchronize()
            NotificationCenter.default.post(name: .clearOptionSettingsChanged, object: nil)
        }
    }

    static let activeBackgroundTabLimitOptions: [Int] = Array(1...8)
}

extension Notification.Name {
    static let trackerProtectionChanged = Notification.Name("mmbrowser.tp.changed")
    static let accurateBlockCountChanged = Notification.Name("mmbrowser.tp.accurateBlockCount.changed")
    static let noImagesChanged = Notification.Name("mmbrowser.noimages.changed")
    static let homeSettingsChanged = Notification.Name("mmbrowser.home.changed")
    static let navigationDirectoryChanged = Notification.Name("mmbrowser.navigation.changed")
    static let searchEngineChanged = Notification.Name("mmbrowser.search.changed")
    static let shortsFocusChanged = Notification.Name("mmbrowser.shorts.changed")
    static let youtubeAdShieldChanged = Notification.Name("mmbrowser.yt.adshield.changed")
    static let youtubeNativePlayerChanged = Notification.Name("mmbrowser.yt.nativePlayer.changed")
    static let xNativePlayerChanged = Notification.Name("mmbrowser.x.nativePlayer.changed")
    static let facebookSponsoredFilterChanged = Notification.Name("mmbrowser.fb.sponsoredFilter.changed")
    static let mediaPlaybackSettingsChanged = Notification.Name("mmbrowser.media.changed")
    static let locationPrivacyChanged = Notification.Name("mmbrowser.location.changed")
    static let globalPrivacyControlChanged = Notification.Name("mmbrowser.gpc.changed")
    static let shareDiagnosticsChanged = Notification.Name("mmbrowser.diagnostics.changed")
    static let clearOptionSettingsChanged = Notification.Name("mmbrowser.clearOption.changed")
    /// Posted after scheduled clear so the browser can close tabs if configured.
    static let clearOptionSessionCleanup = Notification.Name("mmbrowser.clearOption.sessionCleanup")
    /// Media / PiP session started — used for one-time Background Audio discovery tip.
    static let featureDiscoveryMediaStarted = Notification.Name("mmbrowser.featureDiscovery.mediaStarted")
}
