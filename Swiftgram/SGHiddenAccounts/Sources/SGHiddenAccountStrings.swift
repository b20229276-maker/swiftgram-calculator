import Foundation

/// Android source strings for hidden accounts (H2) and per-account mute
/// (H9), copied verbatim from the APK evidence so the iOS copy matches
/// Android word-for-word. Source:
/// `~/workspace/swiftgram/analysis/APK_FEATURE_INVENTORY.md` §3.2.
///
/// These are the ENGLISH source copies only. The shipped UI must use the
/// localised strings (PresentationStrings / SGStrings, owned by the
/// settings/strings worker — Worker 3); do not render these constants
/// directly in production UI. They exist here so the port can be checked
/// against Android without re-opening the APK report.
public enum SGHiddenAccountStrings {
    /// ARSC `0x7f1015c0` — section title.
    public static let hiddenAccounts = "Hidden Accounts"
    /// ARSC `0x7f100083` — settings entry.
    public static let hideAccounts = "Hide accounts"
    /// ARSC `0x7f102b00/01` — action.
    public static let hideAccount = "Hide Account(s)"
    /// Dex `TurboShowAccount` — action.
    public static let showAccount = "Show Account"
    /// ARSC `0x7f1015be` — the notice Android shows for a hidden account.
    /// Keep this exact wording in the iOS hidden-accounts screen.
    public static let hiddenByUserNotice = "The account was hidden by the user"
    /// ARSC `0x7f102f93` (tail) — Android's reveal help. iOS uses its own
    /// reveal gesture (H3, parent/user decision); this copy is the Android
    /// behaviour being replaced, kept for reference only.
    public static let androidRevealHelp =
        "Long press on the button marked with blue arrow to access hidden accounts."
    /// ARSC `0x7f102b3d/3f` — OUT OF SCOPE (G7 Hard, connection suspension).
    /// Listed only so nobody re-adds it here by mistake.
    public static let turnOffAccountUnsupported = "Turn off Account"
    /// ARSC `0x7f102b0c/4b` — H9 mute actions.
    public static let muteAccount = "Mute Account"
    public static let unmuteAccount = "Unmute Account"
}
