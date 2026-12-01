import Foundation
import FirebaseCore
import FirebaseCrashlytics
import FirebaseAnalytics

enum FirebaseBootstrap {
    private static var didConfigure = false

    /// True after a successful `configureIfNeeded()` (plist present and Firebase configured).
    static var isConfigured: Bool { didConfigure }

    /// Configure Firebase once at launch. Safe if `GoogleService-Info.plist` is missing (no-op).
    /// Mac Catalyst MVP skips Firebase until a Mac-specific `GoogleService-Info` is added
    /// (`com.goodcraft.browser-mac` differs from the iOS app id).
    static func configureIfNeeded() {
        guard !didConfigure else { return }
        #if targetEnvironment(macCatalyst)
        #if DEBUG
        print("[Firebase] Mac Catalyst — skip configure (separate Mac Firebase app TBD).")
        #endif
        return
        #else
        guard Bundle.main.path(forResource: "GoogleService-Info", ofType: "plist") != nil else {
            #if DEBUG
            print("[Firebase] GoogleService-Info.plist missing — skip configure. Download it from Firebase Console.")
            #endif
            return
        }
        if FirebaseApp.app() == nil {
            FirebaseApp.configure()
        }
        didConfigure = true
        let diagnostics = AppSettings.shareDiagnostics
        Crashlytics.crashlytics().setCrashlyticsCollectionEnabled(diagnostics)
        Analytics.setAnalyticsCollectionEnabled(diagnostics)
        AppAnalytics.logAppOpen()
        #endif
    }
}
