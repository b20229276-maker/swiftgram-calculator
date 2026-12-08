import Foundation
import SGSimpleSettings

/// Ghost Mode — "Secretly Read Messages" (Android G2) gate.
///
/// Android spec (`analysis/APK_FEATURE_INVENTORY.md` §3.1 G2, ARSC
/// `0x7f1011c4`/`0x7f1011c5`): "Read others' messages without sending read
/// tick (like conversation preview)". The iOS port of that behaviour is a
/// single decision, taken here and nowhere else: while Ghost Mode is on and
/// its Secretly-Read sub-toggle is on, the client must not send any read
/// receipt to the server for incoming messages.
///
/// Every read-marking call site in TelegramCore / TelegramUI must consult
/// this gate before doing anything that would tell the server (or the other
/// party) that a message was read. The patch proposals in
/// `analysis/patches/w4-*.patch.txt` apply it at each site; this file is the
/// only place that knows *what* the flag is.
///
/// Flag source (Worker 3, already landed):
/// `SGSimpleSettings.Keys.ghostModeEnabled` + `.ghostSecretlyRead`, whose
/// effective form is `SGSimpleSettings.isGhostSecretlyReadActive`
/// (`ghostModeEnabled && ghostSecretlyRead`, defaults `false`). The keys are
/// read here through `SGSimpleSettings.Keys.*.rawValue` so a rename in
/// Worker 3's code breaks this build instead of silently gating on a stale
/// string.
///
/// The values are read from `UserDefaults` directly, NOT through
/// `SGSimpleSettings.shared`: the shared instance caches each value in its
/// `@UserDefault` wrapper after the first read, and this gate runs on
/// TelegramCore queues (and in extension processes) where that cache may
/// never have been refreshed. A raw `bool(forKey:)` read is always fresh.
///
/// The flags live in the app-group suite (G-A migration in
/// `SGSimpleSettings.migrate()`), so extension processes see the same
/// values as the app. Reads go through
/// `SGSimpleSettings.liveGhostBool(for:)` (audit 17-B1): fresh on every
/// call, group suite wins when it holds an explicit value, `.standard`
/// only as pre-migration / suite-unreachable fallback — an explicit
/// group `false` is never overridden by a stale standard `true`.
///
/// Thread-safety: every member is a pure read of `UserDefaults` (thread-safe)
/// or of the `provider` static below. `provider` is test-only injection: a
/// unit test (or a host that wants to drive the gate without touching
/// `UserDefaults`) sets it; production code must leave it `nil`.
public enum GhostReadGate {
    /// Test / host override. When non-nil, its value decides everything and
    /// `UserDefaults` is not consulted. Production code must leave this `nil`.
    public static var provider: (() -> Bool)?

    /// True while Ghost Mode + Secretly Read are both on: no read receipt of
    /// any kind may be sent. This is the one predicate every call site uses.
    public static var isSecretlyReadActive: Bool {
        if let provider {
            return provider()
        }
        return SGSimpleSettings.liveIsGhostSecretlyReadActive
    }

    /// Should the client send a read receipt (`messages.readHistory` /
    /// `channels.readHistory` / `messages.readEncryptedHistory`,
    /// `readDiscussion` / `readSavedHistory`) for an incoming message?
    /// `false` while secretly-read is active: the message stays unread
    /// server-side by design (see "Deliberate side effect" below).
    public static func shouldSendReadReceipt() -> Bool {
        return !isSecretlyReadActive
    }

    /// Alias of `shouldSendReadReceipt()`, for call sites phrased as "mark
    /// this chat / these messages read" rather than "send a receipt".
    /// Same decision, same reason; kept as a separate name so the call site
    /// reads naturally.
    public static func shouldMarkRead() -> Bool {
        return !isSecretlyReadActive
    }

    /// Should the client send a content-consumed receipt
    /// (`messages.readMessageContents` / `channels.readMessageContents`)?
    /// This is the per-message tick for mentions, reactions/poll votes, live
    /// locations and view-once content: it tells the sender that particular
    /// content was consumed. Same decision as the history read receipt.
    public static func shouldSendMessageContentsRead() -> Bool {
        return !isSecretlyReadActive
    }

    /// Should the read-state synchronizer push a locally queued read state to
    /// the server (`SynchronizePeerReadState.pushPeerReadState`)? `false`
    /// while secretly-read is active. Callers must NOT treat `false` as
    /// "give up": the queued operation stays pending and is pushed once
    /// ghost is off (see the w4-SynchronizePeerReadState proposal — the
    /// State subsystem's rule is that nothing gives up on an error, and
    /// giving up here would silently discard a read the user made before
    /// enabling ghost).
    public static func shouldPushReadState() -> Bool {
        return !isSecretlyReadActive
    }

}
