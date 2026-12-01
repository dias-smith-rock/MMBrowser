import Foundation

/// Feature gates for the Mac Catalyst MVP (website DMG build).
enum MacMVPFlags {
    /// True when compiling / running as Mac Catalyst.
    static var isMacCatalyst: Bool {
        #if targetEnvironment(macCatalyst)
        true
        #else
        false
        #endif
    }

    /// Ads, UMP, and ATT are disabled on Mac for the first DMG release.
    static var adsEnabled: Bool { !isMacCatalyst }

    /// System Autofill Credential Provider extension is iOS-only.
    static var autofillExtensionEnabled: Bool { !isMacCatalyst }

    /// Prefer in-window floating video instead of system PiP on Mac.
    static var systemPictureInPictureEnabled: Bool {
        #if targetEnvironment(macCatalyst)
        false
        #else
        true
        #endif
    }
}
