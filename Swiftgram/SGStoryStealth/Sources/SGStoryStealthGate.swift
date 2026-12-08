import Foundation
import SGSimpleSettings

/// Story stealth as part of the Ghost panel (Android spec §3.1 G5 + G6).
///
/// This module **reuses** the existing Swiftgram story-stealth implementation
/// and does not rebuild it. The existing pieces, all verified in the repo:
///
/// * Settings: `SGSimpleSettings.storyStealthMode` (default `false`) and
///   `SGSimpleSettings.canUseStealthMode` (default `false`, audit 06-F4:
///   aligned with the server scheme; a web-settings fetch grants it)
///   (`Swiftgram/SGSimpleSettings/Sources/SimpleSettings.swift:112-113`,
///   `275-276`, `413-417`), combined as `isStealthModeEnabled`
///   (`SimpleSettings.swift:677`). (R3: line corrected from 648-650.)
/// * UI: the toggle is shown in the Stories section only when
///   `canUseStealthMode` is true (`SGSettingsController.swift:214-215`),
///   and Worker 3 already shows the same toggle a second time in the Ghost
///   Mode section (`SGSettingsController.swift:244-251`) — one setting,
///   two rows, no new setting created.
/// * Enforcement: `TelegramEngineMessages.markStoryAsSeen`
///   (`submodules/TelegramCore/Sources/TelegramEngine/Messages/
///   TelegramEngineMessages.swift:1809-1816`) returns `.never()` when
///   `isStealthModeEnabled`, so `_internal_markStoryAsSeen` never runs, no
///   `SynchronizeViewStories` operation is enqueued, and
///   `stories.readStories` is never sent. See `w7-report.md` §2 for the
///   end-to-end verification and its caveats.
///
/// ## The Premium gate — read this before promising anything
///
/// `canUseStealthMode` is **not** set from Telegram Premium. It is set from
/// Swiftgram's own server in
/// `Swiftgram/SGAPIWebSettings/Sources/File.swift:16`:
/// `canUseStealthMode = webSettings.global.storiesAvailable`, fetched via
/// `getSGSettings(token:)`. What grants `storiesAvailable` server-side is
/// not determinable from this repo (no server code here), and the scheme
/// default is `storiesAvailable: false`
/// (`Swiftgram/SGWebSettingsScheme/Sources/File.swift:8`). This module does
/// **not** change, force, or bypass that gate in any way.
///
/// Separately, stock Telegram story stealth **is** a Premium feature: the
/// "View Anonymously" entries are offered only when `context.isPremium` /
/// `accountUser.isPremium` (`submodules/ChatListUI/Sources/ChatListController.swift:3579-3589`,
/// `StoryItemSetContainerComponent.swift:6860`), and the server method
/// `stories.activateStealthMode` (called by
/// `_internal_enableStoryStealthMode`, `Stories.swift:3211`) is
/// Premium-only on the server. The permanent client-side suppression above
/// never calls that method, so it needs no Premium *as implemented* — but
/// its availability is still server-gated through `canUseStealthMode`.
/// Nothing in this module unlocks Premium. See `w7-report.md` §1.
///
/// ## What this gate adds
///
/// Two things, and only these:
///
/// 1. `isStoryStealthActive` — one check for call sites that combines the
///    permanent toggle with the Ghost panel and the 25-minute
///    "Hide Next Views" timer (`SGStoryStealthTimer`, G6). The permanent
///    toggle is deliberately **not** gated on Ghost Mode: it is the same
///    setting shown in the Stories section, and gating it on the ghost
///    master would silently disable an existing user-visible toggle.
///    Ghost Mode gates only the *timer* path (the timer can only be
///    started while Ghost Mode is on, and its effect lapses while Ghost
///    Mode is off — see `SGStoryStealthTimer`).
/// 2. `isGhostPanelStoryStealthOn` — the literal triple combination
///    `ghostModeEnabled && storyStealthMode && canUseStealthMode`, for
///    UI that wants to show whether stealth is on *as a Ghost Mode
///    feature* (e.g. a ghost-panel badge). It is a display predicate,
///    not an enforcement gate; enforcement always uses
///    `isStoryStealthActive` / `shouldSuppressStoryViewReport`.
public enum SGStoryStealthGate {
    /// Test seam: when non-nil, overrides the live settings read. Used by
    /// unit tests so they do not depend on `UserDefaults` state. Always
    /// `nil` in the app.
    public static var overrideForTests: Bool? = nil

    /// The existing permanent stealth, unchanged: the user turned the
    /// story-stealth toggle on AND the Swiftgram server says it is
    /// available (`canUseStealthMode`). This is exactly
    /// `SGSimpleSettings.shared.isStealthModeEnabled`.
    public static var isPermanentStealthActive: Bool {
        return SGSimpleSettings.liveStoryStealthMode && SGSimpleSettings.liveCanUseStealthMode
    }

    /// True when story views must not be reported to the server right now:
    /// permanent stealth is on, OR Ghost Mode is on and the "Hide Next
    /// Views" 25-minute window is running. Read live on every call (the
    /// `@UserDefault` properties read `UserDefaults` on access, and the
    /// timer reads its stored end timestamp), so toggling a setting or
    /// letting the timer expire takes effect without relaunch. Flag reads
    /// are live/uncached (audit 17-B1): ghost master from the app-group
    /// suite, story flags raw from `.standard`, so a settings-backup
    /// restore is honoured immediately instead of after relaunch.
    public static var isStoryStealthActive: Bool {
        if let overrideForTests {
            return overrideForTests
        }
        return isStoryStealthActive(
            ghostModeEnabled: SGSimpleSettings.liveGhostModeEnabled,
            storyStealthMode: SGSimpleSettings.liveStoryStealthMode,
            canUseStealthMode: SGSimpleSettings.liveCanUseStealthMode,
            hideNextViewsActive: SGStoryStealthTimer.isHideNextViewsActive()
        )
    }

    /// Pure form of `isStoryStealthActive`, for tests and for call sites
    /// that already hold the flag values.
    ///
    /// - `hideNextViewsActive` is `SGStoryStealthTimer.isHideNextViewsActive()`.
    /// - The permanent branch (`storyStealthMode && canUseStealthMode`) is
    ///   independent of `ghostModeEnabled` by design (see the header doc):
    ///   the Stories-section toggle must keep working when Ghost Mode is
    ///   off. `ghostModeEnabled` gates only the timer branch.
    public static func isStoryStealthActive(
        ghostModeEnabled: Bool,
        storyStealthMode: Bool,
        canUseStealthMode: Bool,
        hideNextViewsActive: Bool
    ) -> Bool {
        return (storyStealthMode && canUseStealthMode)
            || (ghostModeEnabled && hideNextViewsActive)
    }

    /// The literal Ghost-panel combination: Ghost Mode master on AND the
    /// story-stealth toggle on AND the server allows it. Use for display
    /// (ghost-panel row state / badge), never as the enforcement gate —
    /// enforcement is `isStoryStealthActive`, which also covers the
    /// Stories-section toggle on its own and the timer window.
    public static var isGhostPanelStoryStealthOn: Bool {
        return SGSimpleSettings.liveGhostModeEnabled
            && SGSimpleSettings.liveStoryStealthMode
            && SGSimpleSettings.liveCanUseStealthMode
    }

    /// Intent-revealing alias for the enforcement call site
    /// (`TelegramEngineMessages.markStoryAsSeen`, see
    /// `analysis/patches/w7-TelegramEngineMessages.patch.txt`): true when
    /// a story view must not be reported. Identical to
    /// `isStoryStealthActive`; the separate name exists so the patch reads
    /// as a policy decision, not an incidental flag check.
    public static var shouldSuppressStoryViewReport: Bool {
        return isStoryStealthActive
    }
}
