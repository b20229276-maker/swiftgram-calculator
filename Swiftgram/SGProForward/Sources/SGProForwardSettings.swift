import Foundation

/// Persisted settings for Pro Forward and for the in-app toast/banner.
///
/// Source of truth for the values. Persistence here is module-local
/// (`UserDefaults`, `sg.proForward.*` / `sg.toastBanner.*` keys) so this
/// module stays dependency-free. Worker 3 owns
/// `SGSimpleSettings/Sources/SimpleSettings.swift` and the settings UI;
/// `analysis/patches/w15-SimpleSettings.patch.txt` proposes the matching
/// keys there (`proForwardHideNamesDefault`, `proForwardShowDirectButton`,
/// `proForwardConfirmDirect`, toast-banner keys). Worker 3 has now landed
/// those keys in `SGSimpleSettings` (`SGSimpleSettings.proForwardConfirmDirect`,
/// key `proForwardConfirmDirect`). The single adopted name for this setting
/// is `proForwardConfirmDirect` — the old module-local property name
/// `confirmDirectForwarding` no longer exists as a code identifier anywhere
/// in the tree (it survives only inside the preserved UserDefaults key
/// string `sg.proForward.confirmDirectForwarding`, see below).
/// Delegation is still DEFERRED: this module's BUILD is deliberately
/// dependency-free (`deps = []`), so the store cannot import
/// `SGSimpleSettings` yet. Until a follow-up adds that dependency and makes
/// this store delegate, the local key below (`sg.proForward.
/// confirmDirectForwarding`, raw value kept verbatim so existing user values
/// survive) remains the live source of truth for in-module readers
/// (`SGProForwardPlanner`), and the settings UI must write exactly ONE store
/// per toggle — never both `SGSimpleSettings.proForwardConfirmDirect` and
/// this store for the same toggle. Once delegation lands, this local key
/// becomes the migration source only: load() must first copy any value found
/// under it into `SGSimpleSettings.proForwardConfirmDirect`, then delete it,
/// so two live copies never exist.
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

/// Module-local `UserDefaults` persistence for `SGProForwardSettings`.
///
/// Kept separate from `SGSimpleSettings` on purpose (see the header doc
/// on `SGProForwardSettings`): this module must not import
/// `SGSimpleSettings`, and Worker 3 must not be blocked on this module.
/// DELEGATION DEFERRED: `SGSimpleSettings.proForwardConfirmDirect` now
/// exists, but this store still reads/writes the local key below because
/// `SGProForward/BUILD` has `deps = []` and no `SGSimpleSettings`
/// dependency exists to delegate through. Do NOT write both stores for
/// one toggle. Follow-up: add the dependency in BUILD, make `load()`/
/// `save()` delegate to `SGSimpleSettings.shared.proForwardConfirmDirect`,
/// migrate any value found under `sg.proForward.confirmDirectForwarding`
/// into it, then delete the local key — two live copies must not exist.
public final class SGProForwardSettingsStore {
    public enum Key: String, CaseIterable {
        case proForwardHideNamesDefault = "sg.proForward.hideNamesDefault"
        case showDirectForwardButton = "sg.proForward.showDirectForwardButton"
        // Raw value kept verbatim as the migration source for
        // SGSimpleSettings.proForwardConfirmDirect: renaming the case
        // must NOT change the stored string, or existing user values
        // would be lost. Delete this key only as part of the delegation
        // follow-up described on SGProForwardSettings above.
        case proForwardConfirmDirect = "sg.proForward.confirmDirectForwarding"
        // Toast/banner keys live on SGToastBannerSettingsStore; the whole
        // SGToastBannerSettings value is also stored as JSON under this key
        // so backup/restore can move one blob.
        case toastBannerJSON = "sg.toastBanner.json"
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
        if let data = userDefaults.data(forKey: Key.toastBannerJSON.rawValue),
           let decoded = try? JSONDecoder().decode(SGToastBannerSettings.self, from: data) {
            settings.toastBanner = decoded
        }
        return settings
    }

    public func save(_ settings: SGProForwardSettings) {
        userDefaults.set(settings.proForwardHideNamesDefault, forKey: Key.proForwardHideNamesDefault.rawValue)
        userDefaults.set(settings.showDirectForwardButton, forKey: Key.showDirectForwardButton.rawValue)
        userDefaults.set(settings.proForwardConfirmDirect, forKey: Key.proForwardConfirmDirect.rawValue)
        if let data = try? JSONEncoder().encode(settings.toastBanner) {
            userDefaults.set(data, forKey: Key.toastBannerJSON.rawValue)
        }
    }

    /// Removes every key this store owns. Used by "Reset settings".
    public func reset() {
        for key in Key.allCases {
            userDefaults.removeObject(forKey: key.rawValue)
        }
    }
}
