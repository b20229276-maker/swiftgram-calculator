import Foundation
import UIKit

/// Host callbacks for `PatternLockViewController`. The controller never
/// unlocks anything itself: it reports the outcome and the host performs
/// the unlock (app lock: `AppLockContext.unlock()`; hidden chats: Worker 9's
/// gate). This keeps the pattern module free of TelegramCore/AppLock
/// dependencies and is what makes "either unlocks" true — the host treats
/// a pattern success exactly like a PIN success.
public protocol PatternLockViewControllerDelegate: AnyObject {
    /// Verify mode: the drawn pattern matched the stored hash. The host
    /// must now unlock (and, for the app lock, clear the stock lock state
    /// the same way a PIN success does).
    /// NOTE (R4): for the `.hiddenChats` scope this callback does NOT by
    /// itself unlock Worker 9's hidden list — that list is encrypted
    /// under a passcode-derived key the pattern cannot produce (see
    /// `analysis/patches/w11-hidden-chats.patch.txt`, R4 blocker). Do
    /// not treat a hidden-chats pattern success as a list unlock until
    /// the coordinator picks a design for it.
    func patternLockViewControllerDidUnlock(_ controller: PatternLockViewController)
    /// Setup/change mode: a new pattern was enrolled.
    func patternLockViewControllerDidSetPattern(_ controller: PatternLockViewController)
    /// The user cancelled out of setup/change (verify mode has no cancel
    /// unless `allowsCancel` is set — see below).
    func patternLockViewControllerDidCancel(_ controller: PatternLockViewController)
    /// Verify mode only: the user asked to unlock with the PIN instead.
    /// The host presents the stock `PasscodeEntryController`.
    func patternLockViewControllerDidRequestPinUnlock(_ controller: PatternLockViewController)
}

/// The pattern-lock screen: title + instruction, the `PatternView` grid,
/// and the explanatory Android copy. One controller serves three flows:
///
/// - `.setup`: "Choose pattern" → draw → "Draw your pattern again" →
///   match → enrolled; mismatch → "patterns do not match", restart.
/// - `.change`: verify the current pattern first (failures count toward
///   the cooldown, exactly as in verify mode), then the setup steps.
/// - `.verify`: draw the enrolled pattern; a match unlocks. A wrong
///   pattern shakes + shows "Wrong pattern, try again"; 6 failures lock
///   input for 60 s ("Try again in 1 minute"), mirroring the stock
///   passcode lock (`PasscodeCredentialStore` + `PasscodeEntryController`).
///
/// The pending first draw in setup/change lives only in memory
/// (`pendingPattern`) and is dropped on every transition, cancel, or
/// deallocation — it is never written to disk, logs, or pasteboard.
///
/// Accessibility note: drawing a pattern is a drag gesture VoiceOver
/// cannot perform, so the pattern screen is not VoiceOver-operable. The
/// PIN remains the accessible unlock method; hosts must keep the
/// "Use PIN instead" path available (verify mode) and must not make the
/// pattern the *only* unlock method. The view exposes its dot count via
/// `accessibilityValue` so the state is at least announced.
public final class PatternLockViewController: UIViewController {
    public enum Mode {
        /// Enroll a first pattern (no current pattern is required).
        case setup
        /// Replace the enrolled pattern (current pattern verified first).
        case change
        /// Unlock with the enrolled pattern.
        case verify
    }

    private enum Step {
        case verifyCurrent
        case enterNew
        case confirmNew
    }

    public weak var delegate: PatternLockViewControllerDelegate?

    private let store: PatternLockStore
    private let mode: Mode
    /// Verify mode: whether the screen can be dismissed without unlocking
    /// (hidden-chats gate: true; app lock: false — the stock lock screen
    /// has no cancel either).
    private let allowsCancel: Bool
    /// Verify mode: whether to offer the "Use PIN instead" button. True
    /// when a stock PIN is enrolled; the host tells the controller, because
    /// this module does not read the stock credential store.
    private let showsPinAlternative: Bool

    private let patternView = PatternView()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let infoLabel = UILabel()
    private let pinButton = UIButton(type: .system)
    private let cooldownTimerLabel = UILabel()

    private var step: Step
    private var pendingPattern: [Int] = []
    private var cooldownTimer: Timer?
    private var isVerifying: Bool = false

    /// - Parameters:
    ///   - scope: `.appLock` or `.hiddenChats` — separate stored hashes.
    ///   - mode: setup / change / verify.
    ///   - allowsCancel: verify-mode dismissability (see above).
    ///   - showsPinAlternative: show "Use PIN instead" in verify mode.
    ///   - store: injectable for tests; defaults to the Keychain store.
    public init(scope: PatternLockScope, mode: Mode, allowsCancel: Bool = false, showsPinAlternative: Bool = false, store: PatternLockStore? = nil) {
        self.store = store ?? PatternLockStore(scope: scope)
        self.mode = mode
        self.allowsCancel = allowsCancel
        self.showsPinAlternative = showsPinAlternative
        switch mode {
        case .setup:
            self.step = .enterNew
        case .change:
            self.step = .verifyCurrent
        case .verify:
            self.step = .verifyCurrent
        }
        super.init(nibName: nil, bundle: nil)
    }

    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        self.cooldownTimer?.invalidate()
        // The pending first draw must not outlive the screen.
        self.pendingPattern = []
    }

    // MARK: - View

    public override func viewDidLoad() {
        super.viewDidLoad()
        self.view.backgroundColor = .systemBackground

        self.titleLabel.font = UIFont.systemFont(ofSize: 22.0, weight: .semibold)
        self.titleLabel.textAlignment = .center
        self.titleLabel.numberOfLines = 0
        self.view.addSubview(self.titleLabel)

        self.subtitleLabel.font = UIFont.systemFont(ofSize: 15.0)
        self.subtitleLabel.textColor = .secondaryLabel
        self.subtitleLabel.textAlignment = .center
        self.subtitleLabel.numberOfLines = 0
        self.view.addSubview(self.subtitleLabel)

        self.patternView.delegate = self
        self.view.addSubview(self.patternView)

        self.infoLabel.font = UIFont.systemFont(ofSize: 13.0)
        self.infoLabel.textColor = .secondaryLabel
        self.infoLabel.textAlignment = .center
        self.infoLabel.numberOfLines = 0
        self.infoLabel.text = PatternLockStrings.besidesPinCode
        self.view.addSubview(self.infoLabel)

        self.cooldownTimerLabel.font = UIFont.systemFont(ofSize: 15.0)
        self.cooldownTimerLabel.textColor = .systemRed
        self.cooldownTimerLabel.textAlignment = .center
        self.cooldownTimerLabel.isHidden = true
        self.view.addSubview(self.cooldownTimerLabel)

        self.pinButton.setTitle(PatternLockStrings.usePinInstead, for: .normal)
        self.pinButton.addTarget(self, action: #selector(self.pinButtonPressed), for: .touchUpInside)
        self.pinButton.isHidden = !(self.mode == .verify && self.showsPinAlternative)
        self.view.addSubview(self.pinButton)

        if self.mode != .verify || self.allowsCancel {
            self.navigationItem.leftBarButtonItem = UIBarButtonItem(barButtonSystemItem: .cancel, target: self, action: #selector(self.cancelPressed))
        }

        self.updateTexts()
        self.refreshCooldown()
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let bounds = self.view.bounds
        let safeTop = self.view.safeAreaInsets.top
        let safeBottom = self.view.safeAreaInsets.bottom
        let width = bounds.width
        let margin: CGFloat = 24.0

        self.titleLabel.frame = CGRect(x: margin, y: safeTop + 24.0, width: width - 2.0 * margin, height: 30.0)
        self.subtitleLabel.frame = CGRect(x: margin, y: self.titleLabel.frame.maxY + 8.0, width: width - 2.0 * margin, height: 44.0)

        let gridSide = min(width - 2.0 * margin, 320.0)
        self.patternView.frame = CGRect(x: (width - gridSide) / 2.0, y: self.subtitleLabel.frame.maxY + 16.0, width: gridSide, height: gridSide)

        self.cooldownTimerLabel.frame = CGRect(x: margin, y: self.patternView.frame.maxY + 12.0, width: width - 2.0 * margin, height: 22.0)
        self.infoLabel.frame = CGRect(x: margin, y: self.patternView.frame.maxY + 40.0, width: width - 2.0 * margin, height: 40.0)
        self.pinButton.frame = CGRect(x: margin, y: bounds.height - safeBottom - 60.0, width: width - 2.0 * margin, height: 44.0)
    }

    public override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        self.cooldownTimer?.invalidate()
        self.cooldownTimer = nil
    }

    @objc private func cancelPressed() {
        self.pendingPattern = []
        self.delegate?.patternLockViewControllerDidCancel(self)
    }

    @objc private func pinButtonPressed() {
        self.delegate?.patternLockViewControllerDidRequestPinUnlock(self)
    }

    // MARK: - Text

    private func updateTexts() {
        switch self.step {
        case .verifyCurrent:
            switch self.mode {
            case .setup:
                self.titleLabel.text = PatternLockStrings.choosePattern
                self.subtitleLabel.text = PatternLockStrings.drawNewPattern
            case .change:
                self.titleLabel.text = PatternLockStrings.choosePattern
                self.subtitleLabel.text = PatternLockStrings.drawCurrentPattern
            case .verify:
                self.titleLabel.text = PatternLockStrings.choosePattern
                self.subtitleLabel.text = PatternLockStrings.drawCurrentPattern
            }
        case .enterNew:
            self.titleLabel.text = PatternLockStrings.choosePattern
            self.subtitleLabel.text = PatternLockStrings.drawNewPattern
        case .confirmNew:
            self.titleLabel.text = PatternLockStrings.choosePattern
            self.subtitleLabel.text = PatternLockStrings.drawPatternAgain
        }
    }

    private func showSubtitleError(_ text: String) {
        self.subtitleLabel.text = text
        self.subtitleLabel.textColor = .systemRed
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { return }
            self.subtitleLabel.textColor = .secondaryLabel
            self.updateTexts()
        }
    }

    // MARK: - Cooldown (stock parity: 6 failures -> 60 s)

    private func refreshCooldown() {
        self.cooldownTimer?.invalidate()
        self.cooldownTimer = nil
        let remaining: Int
        do {
            remaining = try self.store.cooldownRemaining()
        } catch {
            remaining = 0
        }
        guard remaining > 0 else {
            self.patternView.isInputEnabled = true
            self.cooldownTimerLabel.isHidden = true
            return
        }
        self.patternView.isInputEnabled = false
        self.cooldownTimerLabel.isHidden = false
        self.cooldownTimerLabel.text = PatternLockStrings.tryAgainInOneMinute
        self.cooldownTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.refreshCooldown()
        }
    }

    // MARK: - Pattern handling

    private func handleCompletedPattern(_ pattern: [Int]) {
        guard !self.isVerifying else { return }
        switch self.step {
        case .verifyCurrent:
            self.verifyCurrentPattern(pattern)
        case .enterNew:
            self.pendingPattern = pattern
            self.step = .confirmNew
            self.patternView.clear()
            self.updateTexts()
        case .confirmNew:
            if pattern == self.pendingPattern {
                self.pendingPattern = []
                self.enrollPattern(pattern)
            } else {
                self.pendingPattern = []
                self.step = .enterNew
                self.patternView.showError()
                self.showSubtitleError(PatternLockStrings.patternsDoNotMatch)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                    self?.patternView.clear()
                    self?.updateTexts()
                }
            }
        }
    }

    private func verifyCurrentPattern(_ pattern: [Int]) {
        self.isVerifying = true
        // Hashing runs off-main (100k SHA-256 rounds); the result is
        // delivered back on main, like the stock entry controller's
        // background `verify` + main-thread completion.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let result: Result<Bool, Error> = Result { try self.store.verify(pattern) }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isVerifying = false
                switch result {
                case .success:
                    self.patternView.clear()
                    switch self.mode {
                    case .verify:
                        self.delegate?.patternLockViewControllerDidUnlock(self)
                    case .change:
                        self.step = .enterNew
                        self.updateTexts()
                    case .setup:
                        // Unreachable: setup never verifies a current
                        // pattern. Defensive — do not unlock on it.
                        break
                    }
                case .failure(let error):
                    if let patternError = error as? PatternLockError, case let .cooldown(remaining) = patternError, remaining > 0 {
                        self.patternView.clear()
                        self.refreshCooldown()
                    } else if let patternError = error as? PatternLockError, patternError == .notEnrolled {
                        self.patternView.clear()
                        self.showSubtitleError(PatternLockStrings.wrongPattern)
                    } else {
                        self.patternView.showError()
                        self.showSubtitleError(PatternLockStrings.wrongPattern)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                            self?.patternView.clear()
                            self?.refreshCooldown()
                        }
                    }
                }
            }
        }
    }

    private func enrollPattern(_ pattern: [Int]) {
        self.isVerifying = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let result: Result<Void, Error> = Result { try self.store.setPattern(pattern) }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isVerifying = false
                switch result {
                case .success:
                    self.patternView.clear()
                    self.delegate?.patternLockViewControllerDidSetPattern(self)
                case .failure:
                    self.patternView.showError()
                    self.showSubtitleError(PatternLockStrings.wrongPattern)
                    self.step = .enterNew
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                        self?.patternView.clear()
                        self?.updateTexts()
                    }
                }
            }
        }
    }
}

extension PatternLockViewController: PatternViewDelegate {
    public func patternView(_ view: PatternView, didCompletePattern pattern: [Int]) {
        self.handleCompletedPattern(pattern)
    }

    public func patternView(_ view: PatternView, didDrawShortPattern pattern: [Int]) {
        view.showError()
        self.showSubtitleError(PatternLockStrings.patternTooShort)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            self?.patternView.clear()
            self?.updateTexts()
        }
    }
}
