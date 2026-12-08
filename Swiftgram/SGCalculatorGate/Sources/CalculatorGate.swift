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

    /// True when the live preview must be suppressed for this expression:
    /// it is the secret code, a prefix of it (still being typed — e.g.
    /// "962000×964000" must not preview its product), or an extension of
    /// it (secret followed by more keys must not preview a value derived
    /// from the secret result). The secret expression is never evaluated
    /// for display, in the preview or anywhere else.
    public static func shouldSuppressPreview(forCompactExpression compactExpression: String) -> Bool {
        guard !compactExpression.isEmpty else {
            return false
        }
        return secretCodeVariants.contains(where: { variant in
            variant.hasPrefix(compactExpression) || compactExpression.hasPrefix(variant)
        })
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

    /// True once the code has been entered in the current foreground
    /// session. Reset to false every time the app enters the background
    /// (`markLocked()`, called from AppDelegate's
    /// `handleDidEnterBackground`), so returning to the app always shows
    /// the calculator first again — the gate is not a once-per-process
    /// check. In-memory only — deliberately NOT persisted, so a killed
    /// app always starts gated. Transient resign-active events (Face ID
    /// prompt, Control Centre, call banner) do NOT reset it, so normal
    /// use within a foreground session is uninterrupted.
    /// Lock-guarded backing store (deep-01 R2): readers may one day run
    /// off the main thread (deferring work behind the gate), so access is
    /// synchronized rather than a bare mutable static.
    private static let unlockedLock = NSLock()
    private static var unlockedStorage: Bool = false
    public static var isUnlockedThisLaunch: Bool {
        get {
            unlockedLock.lock()
            defer { unlockedLock.unlock() }
            return unlockedStorage
        }
        set {
            unlockedLock.lock()
            unlockedStorage = newValue
            unlockedLock.unlock()
        }
    }

    /// True while the calculator must be the only thing visible: gate
    /// enabled and the secret code not yet entered in this foreground
    /// session. Nothing Telegram-related (lock screen, splash, deep-link
    /// navigation, recovery alerts) may present or act while this is true.
    public static var isGateLocked: Bool {
        return isEnabled && !isUnlockedThisLaunch
    }

    /// Posted by `markUnlocked()` after the gate view has been cleared.
    /// AppLock observes this to present the PIN/pattern lock screen only
    /// *after* the calculator code — calculator first, always.
    public static let didUnlockNotification = Notification.Name("SGCalculatorGateDidUnlock")

    /// Records a successful secret-code entry and notifies observers
    /// (AppLock) so anything deferred behind the gate can proceed.
    public static func markUnlocked() {
        isUnlockedThisLaunch = true
        NotificationCenter.default.post(name: didUnlockNotification, object: nil)
    }

    /// Re-locks the gate (app entered the background). The next
    /// foreground session starts at the calculator again.
    public static func markLocked() {
        isUnlockedThisLaunch = false
    }
}
