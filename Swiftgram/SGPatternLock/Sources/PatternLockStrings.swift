import Foundation

/// Android strings for the pattern lock, in meaning, from the APK inventory
/// (`APK_FEATURE_INVENTORY.md` §3.2 H8; ARSC ids in parentheses):
///
/// - "Choose pattern" (0x7f100502)
/// - "Draw your (current/new) pattern" (0x7f100e54–57)
/// - "Besides using the pin code, you can also use pattern drawing to unlock"
///   (0x7f101d2c)
/// - "patterns do not match" (0x7f101d2d)
///
/// These are plain Swift constants, not `PresentationStrings` entries: this
/// module must stay buildable without the app bundle's
/// `PresentationStrings.data` (see repo CLAUDE.md — that bundle asset is
/// unavailable in unit-test processes). The strings are English as in the
/// APK's DEFAULT locale; localisation is a host concern (Worker 3 / settings
/// integration) and must not invent translations.
public enum PatternLockStrings {
    /// ARSC 0x7f100502. Title of the setup screen.
    public static let choosePattern = "Choose pattern"

    /// ARSC 0x7f100e54–57, "current" variant. Shown when verifying the
    /// existing pattern before a change, and on the unlock screen.
    public static let drawCurrentPattern = "Draw your current pattern"

    /// ARSC 0x7f100e54–57, "new" variant. Shown for the first draw in setup.
    public static let drawNewPattern = "Draw your new pattern"

    /// Shown for the confirmation draw in setup/change: the second draw must
    /// reproduce the first.
    public static let drawPatternAgain = "Draw your pattern again"

    /// ARSC 0x7f101d2c. Explanatory copy shown on the pattern screens (and
    /// proposed for the lock-settings row): the pattern is an *alternative*
    /// to the PIN — either unlocks.
    public static let besidesPinCode =
        "Besides using the pin code, you can also use pattern drawing to unlock"

    /// ARSC 0x7f101d2d. Shown when the confirmation draw differs from the
    /// first draw in setup/change.
    public static let patternsDoNotMatch = "patterns do not match"

    /// Shown when a drawn pattern is shorter than the minimum. New copy —
    /// no Android string was found for this case; do not attribute it to
    /// the APK.
    public static let patternTooShort = "Connect at least 4 dots"

    /// Shown when the drawn pattern does not match the stored one on
    /// verify/unlock. New copy (the APK's "patterns do not match" is the
    /// setup-confirmation string); kept distinct so the two cases are not
    /// conflated in the UI.
    public static let wrongPattern = "Wrong pattern, try again"

    /// Mirrors the stock passcode lock's `PasscodeSettings_TryAgainIn1Minute`
    /// behaviour (see `PatternLockStore`, which mirrors
    /// `PasscodeCredentialStore`'s 6-failure / 60 s rule): after the
    /// failure threshold the lock refuses input for 60 seconds.
    /// (R4 fix: the earlier comment named `PatternLockAttemptTracker`,
    /// a type that does not exist — the attempt handling lives in
    /// `PatternLockStore`.)
    public static let tryAgainInOneMinute = "Try again in 1 minute"

    /// Offered on the pattern unlock screen when a PIN is also enrolled, so
    /// the user can switch to the stock passcode entry. New copy.
    public static let usePinInstead = "Use PIN instead"

    /// Shown when the stored pattern record cannot be used (corrupt or
    /// Keychain failure) instead of misleadingly reporting a wrong
    /// pattern (audit C3). New copy. The PIN remains the recovery path,
    /// and the pattern can then be reset/removed in settings after PIN
    /// authentication.
    /// Title of the verify/unlock screen (audit L3: it previously read
    /// "Choose pattern" even when unlocking). New copy.
    public static let patternLockTitle = "Pattern Lock"

    /// Subtitle of the verify/unlock screen. New copy.
    public static let drawPattern = "Draw your pattern"

    public static let patternUnavailable = "Pattern unavailable. Use your PIN, then reset it in settings"

    /// Confirmation for the PIN-authenticated pattern removal in
    /// settings (audit C2): removal no longer requires remembering the
    /// current pattern. New copy.
    public static let removePatternConfirmation = "The pattern will be removed. You will unlock with your PIN code only."

    /// Destructive button title for pattern removal. New copy.
    public static let removePattern = "Remove Pattern"

    /// Appended to the turn-passcode-off confirmation when a pattern is
    /// enrolled, because turning the PIN off also removes the pattern
    /// (audit H3). New copy.
    public static let turnOffAlsoRemovesPattern = "Your pattern lock will also be removed."
}
