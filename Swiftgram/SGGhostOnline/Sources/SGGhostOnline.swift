import Foundation
import SGSimpleSettings
import SwiftSignalKit

/// Ghost hide-online (G3) gating — Swiftgram port of the Android mod's
/// "Hide Online Status" (spec `APK_FEATURE_INVENTORY.md` §3.1 G3:
/// ARSC `0x7f1011c6`/`0x7f1011c7`, dex `GhostHideStatus` /
/// `GhostHideStatusDes`): "Your online status will be hidden from others
/// (till you send a new message)".
///
/// ## Where the online ping lives (verified by repo-wide grep, 2026-12-07)
///
/// The ONLY `account.updateStatus` sender in the whole repo is
/// `AccountPresenceManagerImpl.updatePresence`
/// (`submodules/TelegramCore/Sources/State/ManagedAccountPresence.swift:56,60`):
///
/// * online  -> `Api.functions.account.updateStatus(offline: .boolFalse)`,
///   re-sent every 30 s by a timer while online;
/// * offline -> `Api.functions.account.updateStatus(offline: .boolTrue)` once,
///   timer invalidated.
///
/// That manager is driven by exactly one signal,
/// `Account.shouldKeepOnlinePresence` (`Promise<Bool>`), whose only `true`
/// producer is `SharedWakeupManager.updateAccounts`
/// (`submodules/TelegramUI/Sources/SharedWakeupManager.swift:1150`):
/// `account.shouldKeepOnlinePresence.set(.single(primary && self.inForeground))`.
/// The `false` producers are the same function's background branch (:1197)
/// and `ApplicationContext.deinit` (`:871`).
///
/// ## Design: gate at the producer, not at the RPC
///
/// This module does NOT send or intercept any MTProto call. It supplies the
/// single predicate that `SharedWakeupManager` (see patch proposal
/// `analysis/patches/w5-SharedWakeupManager.patch.txt`) applies before it
/// sets `shouldKeepOnlinePresence`. While the gate is closed the presence
/// manager sees `false`, so it sends `account.updateStatus(offline: true)`
/// once and never starts the 30 s re-ping timer. That is exactly the stock
/// backgrounded state — no new server-visible behaviour is invented, and no
/// TelegramCore file needs to change (TelegramCore must never import an
/// app-level Swiftgram module; see `PORT_NOTES.md`).
///
/// ## What this is NOT
///
/// * **Not stock last-seen privacy.** Telegram's "Last Seen & Online"
///   privacy setting (`Privacy: who can see my last seen`) only controls
///   *who* may see the status; it does not stop the client from telling the
///   server it is online. This gate stops the online ping itself.
/// * **Not full invisibility, and not per-account offline (G7).** The server
///   marks an account online when it acts — sending a message re-exposes
///   online status until the next offline ping, exactly as on Android
///   ("till you send a new message"). Truly suspending an account's
///   connection (G7, `TurboTurnOffAccount`) is out of scope here; see
///   `PORT_NOTES.md`.
/// * **Not typing/read hiding.** G2 (secretly read) and G4 (hide typing) are
///   separate workers; this module gates only the online ping.
///
/// ## Flag dependency (Worker 3 — LANDED, verified 2026-12-07)
///
/// The toggles live in `SGSimpleSettings` (Worker 3):
/// `SGSimpleSettings.Keys.ghostModeEnabled` / `.ghostHideOnlineStatus`
/// (`SimpleSettings.swift:114-116`, defaults `:281-283`, `@UserDefault`
/// properties `:435-442`) and the computed
/// `isGhostHideOnlineStatusActive` (`:688-689`, "ghostModeEnabled &&
/// ghostHideOnlineStatus"). This module reads that computed property — the
/// same pattern Worker 3's header prescribes ("Read these, not the raw
/// sub-toggle properties") and the same shape as sibling module
/// `SGGhostTyping`. The flags live in standard `UserDefaults` (not the app
/// group), so `UserDefaults.didChangeNotification` fires in the app process
/// when they change.
public enum SGGhostOnline {
    /// Test seam: when non-nil, overrides the settings read. Used by unit
    /// tests so they do not depend on `UserDefaults` state. Always `nil` in
    /// the app. (Same seam as `SGGhostTyping.overrideForTests`.)
    public static var overrideForTests: Bool? = nil

    /// The gate is closed: ghost mode is on AND hide-online is on.
    /// Both must be on — hide-online alone (master off) must not suppress
    /// presence, mirroring Android where G3 is a sub-toggle of G1.
    /// Read live on every call from the app-group suite via
    /// `SGSimpleSettings.liveIsGhostHideOnlineActive`, bypassing the
    /// `@UserDefault` cache (audit 04-BUG-3 / 17-B1: backup restore and
    /// other processes write behind that cache). Toggling — or restoring
    /// a backup — takes effect without relaunch. Defaults to `false`
    /// (gate open) until the user turns both toggles on.
    public static var isHideOnlineActive: Bool {
        if let overrideForTests {
            return overrideForTests
        }
        return SGSimpleSettings.liveIsGhostHideOnlineActive
    }

    /// A signal of `isHideOnlineActive`, emitting the current value first
    /// and then on every `UserDefaults` change. Same shape as
    /// `sgSimpleSettingsBoolSignal` (`SGChatListSimpleSettingsSignal`):
    /// initial value + `UserDefaults.didChangeNotification`, de-duplicated.
    /// `SharedWakeupManager` subscribes to this so flipping the toggle
    /// takes effect immediately, without waiting for a foreground /
    /// background transition.
    ///
    /// The observer is registered with `object: nil` (not
    /// `UserDefaults.standard`) on purpose: the ghost flags live in the
    /// app-group suite, and the notification for that suite must reach
    /// this signal. Spurious wakeups from
    /// unrelated defaults changes are harmless — the signal is
    /// `distinctUntilChanged`, so only a real flip of the gate re-emits.
    /// (R2 fix: observing `.standard` only would go silent after a
    /// group-suite migration.)
    public static func hideOnlineActiveSignal() -> Signal<Bool, NoError> {
        let initial = Signal<Bool, NoError>.single(isHideOnlineActive)
        let changes = Signal<Bool, NoError> { subscriber in
            let observer = NotificationCenter.default.addObserver(
                forName: UserDefaults.didChangeNotification,
                object: nil,
                queue: nil
            ) { _ in
                subscriber.putNext(isHideOnlineActive)
            }
            return ActionDisposable {
                NotificationCenter.default.removeObserver(observer)
            }
        }
        return (initial |> then(changes)) |> distinctUntilChanged
    }

    /// The single gating helper. Given the raw "should this account report
    /// online" intent (what `SharedWakeupManager` would otherwise set on
    /// `Account.shouldKeepOnlinePresence`), return the effective value:
    /// `false` while hide-online is active, the request unchanged otherwise.
    public static func effectiveShouldKeepOnlinePresence(_ requested: Bool) -> Bool {
        return requested && !isHideOnlineActive
    }

    /// Convenience for the `SharedWakeupManager.updateAccounts` call site:
    /// the exact expression that replaces
    /// `primary && self.inForeground` there.
    public static func gatedShouldKeepOnlinePresence(primary: Bool, inForeground: Bool) -> Bool {
        return effectiveShouldKeepOnlinePresence(primary && inForeground)
    }
}
