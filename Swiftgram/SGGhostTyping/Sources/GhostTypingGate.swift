import Foundation
import SGSimpleSettings

/// Single gating helper for Ghost Mode — Hide Typing (Android spec §3.1 G4).
///
/// Android (APK evidence): `GhostHideTyping` / `GhostHideTypingDes`
/// ("Your status like typing, sending, recording etc... will not be sent to
/// others"). The iOS port suppresses **only the network send** of those
/// statuses, never the local UI: the composer still shows the recording
/// indicator, upload progress still renders, the sticker panel still works.
/// All of that local state is driven by local promises/managers, not by the
/// `messages.setTyping` round-trip, so gating the send cannot break it.
///
/// ## Where the gate is applied
///
/// Every outbound activity in the client funnels through one choke point —
/// `managedLocalTypingActivities` → `requestActivity` in
/// `submodules/TelegramCore/Sources/State/ManagedLocalInputActivities.swift`
/// — which is the only place `messages.setTyping` /
/// `messages.setEncryptedTyping` is issued for local activities. That is the
/// required (P0) patch: one guard there covers all twelve activity kinds,
/// in cloud chats and in secret chats, including producers added later.
/// The per-call-site patches in `analysis/patches/w6-*.patch.txt` are
/// defense-in-depth (they skip recording the local activity at all); they
/// are optional and must never gate a *clear* (`isPresent: false`) or a
/// disposable's disposal, or local manager state goes stale.
///
/// ## Flags (dependency on Worker 3 — LANDED)
///
/// `ghostModeEnabled` (master switch, G1) and `ghostHideTyping` (G4) are
/// owned by `SGSimpleSettings` (Worker 3, landed 2026-12-07:
/// `SimpleSettings.swift:114-117`, defaults `:281-284`, `@UserDefault`
/// properties `:435-445`, computed `isGhostHideTypingActive` `:691-693`).
/// This gate reads the computed `isGhostHideTypingActive` — the form
/// Worker 3's header prescribes ("Read these, not the raw sub-toggle
/// properties") — not the raw properties. (R2 fix: the module was written
/// before Worker 3 landed, against the raw names; it now uses the typed
/// computed API like `SGGhostOnline`.)
public enum GhostTypingGate {
    /// Test seam: when non-nil, overrides the settings read. Used by unit
    /// tests so they do not depend on `UserDefaults` state. Always `nil` in
    /// the app.
    public static var overrideForTests: Bool? = nil

    /// True when Ghost Mode is on AND Hide Typing is on. This is the only
    /// condition under which any activity send is suppressed. Read live on
    /// every call (the `@UserDefault` properties read `UserDefaults` on
    /// access), so toggling the setting takes effect without relaunch —
    /// including mid-typing: the next `requestActivity` sees the new value.
    public static var isHideTypingActive: Bool {
        if let overrideForTests {
            return overrideForTests
        }
        // Worker 3 (landed): SGSimpleSettings.isGhostHideTypingActive
        // (G1 master && G4 sub-toggle). Read the computed property, not
        // the raw sub-toggles — see the header doc. (R2 fix.)
        return SGSimpleSettings.shared.isGhostHideTypingActive
    }

    /// Whether a `messages.setTyping` broadcast for this activity kind may
    /// be sent. Uniform policy today: **all** kinds are suppressed while
    /// Hide Typing is active. The per-kind parameter exists so a future
    /// policy can exempt a kind (e.g. uploads) without touching call sites;
    /// any such exemption must be a deliberate product decision, not a
    /// default, because the Android spec hides "typing, sending, recording
    /// etc..." as one behaviour.
    public static func shouldSendActivity(_ kind: GhostActivityKind) -> Bool {
        _ = kind
        return !isHideTypingActive
    }

    /// Whether the `sendMessageStopDraftAction` (`messages.setTyping`) that
    /// tells a peer to stop broadcasting their live typing draft may be
    /// sent (`_internal_stopIncomingTypingDraft` in `TypingDraftStop.swift`).
    /// Suppressed for consistency — it is still a `messages.setTyping` call
    /// from this client. The local optimistic update that hides the draft
    /// (`applyTypingDraftStop`) is NOT gated: it is local UI state, and the
    /// peer's draft expires on its own timeout if the stop never arrives.
    /// Cost of suppressing: the peer keeps broadcasting their draft for a
    /// while (ignored locally); nothing visible leaks.
    public static func shouldSendDraftStop() -> Bool {
        return !isHideTypingActive
    }
}
