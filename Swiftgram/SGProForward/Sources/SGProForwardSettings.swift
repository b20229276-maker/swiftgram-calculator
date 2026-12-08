import Foundation

/// Persisted settings for Pro Forward and for the in-app toast/banner.
///
/// Single source of truth (audit D10-02/F6): the `SGSimpleSettings`
/// keys `proForwardHideNamesDefault`, `proForwardShowDirectButton`,
/// `proForwardConfirmDirect` and the toast scalar keys
/// `toastBannerPosition`/`toastBannerMargin`/`toastBannerType`/
/// `toastBannerTimeoutSeconds`, all in `UserDefaults.standard`. This
/// store reads/writes those exact key strings directly (no import, so
/// the module stays dependency-free); the settings UI writes the same
/// keys through `SGSimpleSettings`, and backup snapshots them. The old
/// module-local `sg.proForward.*` keys and the `sg.toastBanner.json`
/// blob are migrated into these keys and deleted by
/// `SGSimpleSettings.migrateLegacyDualStores()` — two live copies must
/// never exist again.
///
/// Defaults mirror the Android mod's behaviour as evidenced in
/// `APK_FEATURE_INVENTORY.md` §3.4:
/// - Pro Forward hides the sender name by default (that is the point of
///   the action: "Subscribers/Members won't see they were forwarded",
///   ARSC `0x7f10115f`).
/// - The direct-forward button is shown by default ("Show direct forward
///   button").
/// - Direct forwarding asks for confirmation by default ("Confirm Direct
///   Forwarding") — a one-tap send to the wrong chat is not undoable.
/// - The banner defaults to the bottom, matching stock iOS
///   `UndoOverlayController` usage (`.bottom` throughout the chat list
///   and chat controllers).
public struct SGProForwardSettings: Codable, Equatable {
    /// One-tap Pro Forward forwards with the sender name hidden.
    public var proForwardHideNamesDefault: Bool
    /// Show the "Forward directly" button in the forward-options sheet.
    public var showDirectForwardButton: Bool
    /// Ask for confirmation before a direct forward is committed.
    /// Adopted name `proForwardConfirmDirect`, matching
    /// `SGSimpleSettings.proForwardConfirmDirect`.
    public var proForwardConfirmDirect: Bool
    /// Toast/banner settings (iOS has no Android-style toasts; see
    /// `SGToastBannerSettings`).
    public var toastBanner: SGToastBannerSettings

    public static let defaultSettings = SGProForwardSettings(
        proForwardHideNamesDefault: true,
        showDirectForwardButton: true,
        proForwardConfirmDirect: true,
        toastBanner: SGToastBannerSettings.defaultSettings
    )

    public init(
        proForwardHideNamesDefault: Bool = true,
        showDirectForwardButton: Bool = true,
        proForwardConfirmDirect: Bool = true,
        toastBanner: SGToastBannerSettings = SGToastBannerSettings.defaultSettings
    ) {
        self.proForwardHideNamesDefault = proForwardHideNamesDefault
        self.showDirectForwardButton = showDirectForwardButton
        self.proForwardConfirmDirect = proForwardConfirmDirect
        self.toastBanner = toastBanner
    }
}

/// `UserDefaults` persistence for `SGProForwardSettings` over the
/// unified `SGSimpleSettings` keys (see the header note). Missing keys
/// fall back to the registered defaults (all three Pro Forward booleans
/// default to true, so absence must not read as false).
public final class SGProForwardSettingsStore {
    public enum Key: String, CaseIterable {
        case proForwardHideNamesDefault = "proForwardHideNamesDefault"
        case showDirectForwardButton = "proForwardShowDirectButton"
        case proForwardConfirmDirect = "proForwardConfirmDirect"
        case toastBannerPosition = "toastBannerPosition"
        case toastBannerMargin = "toastBannerMargin"
        case toastBannerType = "toastBannerType"
        case toastBannerTimeoutSeconds = "toastBannerTimeoutSeconds"
    }

    private let userDefaults: UserDefaults

    public init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
    }

    public func load() -> SGProForwardSettings {
        var settings = SGProForwardSettings.defaultSettings
        if userDefaults.object(forKey: Key.proForwardHideNamesDefault.rawValue) != nil {
            settings.proForwardHideNamesDefault = userDefaults.bool(forKey: Key.proForwardHideNamesDefault.rawValue)
        }
        if userDefaults.object(forKey: Key.showDirectForwardButton.rawValue) != nil {
            settings.showDirectForwardButton = userDefaults.bool(forKey: Key.showDirectForwardButton.rawValue)
        }
        if userDefaults.object(forKey: Key.proForwardConfirmDirect.rawValue) != nil {
            settings.proForwardConfirmDirect = userDefaults.bool(forKey: Key.proForwardConfirmDirect.rawValue)
        }
        if let position = SGToastBannerPosition(rawValue: userDefaults.string(forKey: Key.toastBannerPosition.rawValue) ?? "") {
            settings.toastBanner.position = position
        }
        if userDefaults.object(forKey: Key.toastBannerMargin.rawValue) != nil {
            settings.toastBanner.margin = userDefaults.double(forKey: Key.toastBannerMargin.rawValue)
        }
        if let type = SGToastBannerType(rawValue: userDefaults.string(forKey: Key.toastBannerType.rawValue) ?? "") {
            settings.toastBanner.type = type
        }
        if userDefaults.object(forKey: Key.toastBannerTimeoutSeconds.rawValue) != nil {
            settings.toastBanner.timeoutSeconds = userDefaults.double(forKey: Key.toastBannerTimeoutSeconds.rawValue)
        }
        return settings
    }

    public func save(_ settings: SGProForwardSettings) {
        userDefaults.set(settings.proForwardHideNamesDefault, forKey: Key.proForwardHideNamesDefault.rawValue)
        userDefaults.set(settings.showDirectForwardButton, forKey: Key.showDirectForwardButton.rawValue)
        userDefaults.set(settings.proForwardConfirmDirect, forKey: Key.proForwardConfirmDirect.rawValue)
        userDefaults.set(settings.toastBanner.position.rawValue, forKey: Key.toastBannerPosition.rawValue)
        userDefaults.set(settings.toastBanner.margin, forKey: Key.toastBannerMargin.rawValue)
        userDefaults.set(settings.toastBanner.type.rawValue, forKey: Key.toastBannerType.rawValue)
        userDefaults.set(settings.toastBanner.timeoutSeconds, forKey: Key.toastBannerTimeoutSeconds.rawValue)
    }

    /// Removes every key this store owns. Used by "Reset settings".
    public func reset() {
        for key in Key.allCases {
            userDefaults.removeObject(forKey: key.rawValue)
        }
    }
}
