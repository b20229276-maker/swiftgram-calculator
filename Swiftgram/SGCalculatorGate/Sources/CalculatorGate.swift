import Foundation

/// Calculator-gate constants and launch state.
///
/// The secret code is EXACTLY the Android one, kept verbatim per the user's
/// decision ("keep the exact same secret code"). Android source:
/// `com.omar.calc.MainActivity.SECRET = "962000×964000+2"` (smali-verified,
/// apktool 2.7.0). There is no settings screen to change it in Android, and
/// there is none here either — by design, matching the APK.
public enum CalculatorGate {
    /// The code as typed on the on-screen keys: 962000, "×", 964000, "+", 2.
    public static let secretCode = "962000×964000+2"
    /// Accepted spellings, exactly as in Android `onEquals` (smali lines
    /// 832/841/849): the "×" key spelling, plus "*" and "x" spellings.
    public static let secretCodeVariants: [String] = [
        "962000×964000+2",
        "962000*964000+2",
        "962000x964000+2",
    ]

    /// True when the expression (spaces removed) is one of the three secret
    /// spellings. Checked in `onEquals` *before* any calculation, exactly
    /// as in Android — a secret expression is never evaluated or shown as a
    /// result.
    public static func isSecretCode(_ compactExpression: String) -> Bool {
        return secretCodeVariants.contains(compactExpression)
    }

    /// The gate is enabled by default and has no user-facing off switch
    /// (Android has none either). Set to `false` only from a debug build /
    /// launch argument to work on Telegram directly; see PORT_NOTES.md.
    public static var isEnabled: Bool {
        #if DEBUG
        if CommandLine.arguments.contains("--sg-no-calculator-gate") {
            return false
        }
        #endif
        return true
    }

    /// Set to true once the code has been entered in this launch, so the
    /// gate is not shown again if the app is backgrounded and foregrounded
    /// (Android: once `LaunchActivity` is open it stays open; the calculator
    /// is only the entry gate). Reset on process launch (in-memory only —
    /// deliberately NOT persisted, so a killed app always starts gated).
    public static var isUnlockedThisLaunch: Bool = false
}
