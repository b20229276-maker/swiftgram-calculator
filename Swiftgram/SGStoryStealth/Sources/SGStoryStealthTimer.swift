import Foundation

/// "Hide Next Views" — the 25-minute story-view timer (Android spec §3.1 G6).
///
/// Android evidence: ARSC `0x7f1015db` = `'Hide Next Views'`,
/// `0x7f1015dc` = `'Hide my views in the next 25 minutes.'`
///
/// ## This is NOT the server stealth mode
///
/// Stock Telegram already has a 25-minute stealth mode, and it is a
/// **Premium** feature: `stories.activateStealthMode` (called by
/// `_internal_enableStoryStealthMode`,
/// `submodules/TelegramCore/Sources/TelegramEngine/Messages/Stories.swift:3211`),
/// offered in the UI only to Premium users
/// (`ChatListController.swift:3579`,
/// `StoryItemSetContainerComponent.swift:6861`) via the
/// `StoryStealthModeSheetScreen` sheet. Its future period comes from the
/// server app config (`stories_stealth_future_period`, default fallback
/// `25 * 60` in the UI) and it also hides views retroactively for the past
/// 5 minutes (`stories_stealth_past_period`). This timer deliberately does
/// **none** of that: it never calls `activateStealthMode`, never touches
/// the server stealth state, and needs no Premium.
///
/// ## What it does instead
///
/// It records a local 25-minute window in `UserDefaults` (own key, in this
/// module — not in `SGSimpleSettings`, which Worker 1 owns). While the
/// window is running, `SGStoryStealthGate.isStoryStealthActive` is true
/// and the proposed `markStoryAsSeen` patch suppresses the view report
/// client-side, by exactly the same mechanism as the existing permanent
/// stealth gate (return `.never()` before any `stories.readStories` /
/// `stories.incrementStoryViews` is issued). Consequences of the
/// local-only design, stated plainly:
///
/// * No retroactive hiding: views already reported before the timer
///   started stay reported. Server stealth hides the past 5 minutes;
///   this timer cannot.
/// * No server-side record: if the user views a story from another
///   device / client while the timer runs here, that view is reported.
/// * Expiry is lazy: the stored end timestamp is checked on read. A
///   stale (expired) value is treated as inactive and cleared on read.
/// * The window only has effect while Ghost Mode is on. Starting requires
///   `ghostModeEnabled`; if Ghost Mode is switched off mid-window the
///   gate ignores the window (it resumes if Ghost Mode is switched back
///   on before expiry). This ties G6 to the Ghost panel, where Android
///   puts it, instead of creating a second free-standing stealth switch.
///
/// ## Persistence
///
/// One `TimeInterval` (unix end timestamp) under
/// `sg.storyStealth.hideNextViewsUntilTimestamp` in `UserDefaults`.
/// Standard defaults (like the neighbouring `storyStealthMode` flag) —
/// the gating code runs in the app process and no extension needs this
/// value. Deleting/reinstalling the app clears it, which can only end a
/// hiding window early, never extend one.
public enum SGStoryStealthTimer {
    /// Android G6 duration, matching the stock server stealth future
    /// period fallback (`25 * 60` in `ChatListControllerStoryStealthMode`
    /// and `StoryItemSetContainerViewSendMessage`).
    public static let hideNextViewsDuration: TimeInterval = 25 * 60

    /// Test seam: the defaults instance the timer reads/writes. Always
    /// `.standard` in the app.
    public static var userDefaults: UserDefaults = .standard

    private static let hideNextViewsUntilKey = "sg.storyStealth.hideNextViewsUntilTimestamp"

    /// Starts a "Hide Next Views" window of `duration` (default 25 min)
    /// from `now`. Returns `false` and stores nothing when Ghost Mode is
    /// off (`ghostModeEnabled == false`) — the caller should surface the
    /// ghost-off state instead of starting a window that would have no
    /// effect. Returns `true` when a window was (re)started; starting
    /// again while a window is running restarts it from now.
    @discardableResult
    public static func startHideNextViews(
        duration: TimeInterval = hideNextViewsDuration,
        now: Date = Date(),
        ghostModeEnabled: Bool
    ) -> Bool {
        guard ghostModeEnabled, duration > 0 else {
            return false
        }
        userDefaults.set(now.timeIntervalSince1970 + duration, forKey: hideNextViewsUntilKey)
        return true
    }

    /// Cancels any running window immediately. Views after this call are
    /// reported normally (unless permanent stealth is on).
    public static func cancelHideNextViews() {
        userDefaults.removeObject(forKey: hideNextViewsUntilKey)
    }

    /// End of the running window, or `nil` when no window is running.
    /// An expired stored value is treated as no window and cleared.
    public static func hideNextViewsEndsAt(now: Date = Date()) -> Date? {
        let endTimestamp = userDefaults.double(forKey: hideNextViewsUntilKey)
        guard endTimestamp > 0 else {
            return nil
        }
        let endsAt = Date(timeIntervalSince1970: endTimestamp)
        guard endsAt > now else {
            // Expired: lazy cleanup so a stale value can never be mistaken
            // for an active window by a reader that forgets to check time.
            userDefaults.removeObject(forKey: hideNextViewsUntilKey)
            return nil
        }
        return endsAt
    }

    /// Seconds remaining in the running window, or `nil` when no window
    /// is running. Use for the ghost-panel countdown label.
    public static func hideNextViewsRemaining(now: Date = Date()) -> TimeInterval? {
        guard let endsAt = hideNextViewsEndsAt(now: now) else {
            return nil
        }
        return endsAt.timeIntervalSince(now)
    }

    /// True while a window is running at `now`, regardless of Ghost Mode.
    /// The *gate* (`SGStoryStealthGate.isStoryStealthActive`) additionally
    /// requires Ghost Mode on; this raw check is for display (countdown)
    /// and tests.
    public static func isHideNextViewsActive(now: Date = Date()) -> Bool {
        return hideNextViewsEndsAt(now: now) != nil
    }
}
