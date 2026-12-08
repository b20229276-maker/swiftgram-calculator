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

    /// Host authorization check consulted immediately before a new
    /// pattern is committed (audit H1). Settings sets this to re-validate
    /// the settings PIN session (operation still accepted and session
    /// still valid) so a session revoked by backgrounding/locking/account
    /// switch — or expired — cannot complete an in-flight enrollment.
    /// When set, the check and the store write run as one main-queue
    /// unit, so a main-queue revocation cannot interleave between them.
    /// Returning `false` aborts enrollment and reports cancellation.
    /// Nil (app-lock verify) keeps the background enrollment path.
    public var shouldCommitPatternChange: (() -> Bool)?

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
    /// In-memory failure bookkeeping (audit M2): if persisting a failure
    /// to the Keychain fails, the store still reports `.mismatch`, and
    /// this counter imposes the same 6-failure / 60 s cooldown locally
    /// so write failures cannot grant unlimited guesses.
    private var consecutiveMismatches: Int = 0
    private var localCooldownDeadlineUptime: TimeInterval = 0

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
        NotificationCenter.default.removeObserver(self)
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
        self.cooldownTimerLabel.numberOfLines = 0
        self.cooldownTimerLabel.isHidden = true
        self.view.addSubview(self.cooldownTimerLabel)

        self.pinButton.setTitle(PatternLockStrings.usePinInstead, for: .normal)
        self.pinButton.addTarget(self, action: #selector(self.pinButtonPressed), for: .touchUpInside)
        self.pinButton.isHidden = !(self.mode == .verify && self.showsPinAlternative)
        self.view.addSubview(self.pinButton)

        if self.mode != .verify || self.allowsCancel {
            self.navigationItem.leftBarButtonItem = UIBarButtonItem(barButtonSystemItem: .cancel, target: self, action: #selector(self.cancelPressed))
        }

        // Audit H2: the drawn path must never survive into the app
        // switcher / covering-view snapshot. Clear and hide it as soon
        // as the app resigns active (before the system snapshot), and
        // restore on becoming active again.
        NotificationCenter.default.addObserver(self, selector: #selector(self.applicationWillResignActive), name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(self.applicationDidEnterBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(self.applicationDidBecomeActive), name: UIApplication.didBecomeActiveNotification, object: nil)

        self.updateTexts()
        self.refreshCooldown()
    }

    @objc private func applicationWillResignActive() {
        self.clearDrawnPatternForSnapshot()
    }

    @objc private func applicationDidEnterBackground() {
        self.clearDrawnPatternForSnapshot()
    }

    @objc private func applicationDidBecomeActive() {
        self.patternView.isHidden = false
        if self.isViewLoaded {
            self.refreshCooldown()
        }
    }

    private func clearDrawnPatternForSnapshot() {
        self.patternView.clear()
        self.patternView.isHidden = true
        // A half-finished enrollment must not resume after backgrounding:
        // drop the pending first draw and restart at enter-new. The host
        // additionally re-validates authorization at commit (H1) and
        // pops this screen on settings-session revocation.
        self.pendingPattern = []
        if self.step == .confirmNew {
            self.step = .enterNew
            if self.isViewLoaded {
                self.updateTexts()
            }
        }
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let bounds = self.view.bounds
        let safeTop = self.view.safeAreaInsets.top
        let safeBottom = self.view.safeAreaInsets.bottom
        let width = bounds.width
        let margin: CGFloat = 24.0

        // Audit M6: size the grid from height as well as width, so in
        // landscape / short-height layouts the grid and the PIN button
        // do not overlap and the bottom dots stay reachable. Compact
        // heights shrink the label block and drop the info label.
        let compact = bounds.height < 500.0
        let titleHeight: CGFloat = compact ? 26.0 : 30.0
        let subtitleHeight: CGFloat = compact ? 22.0 : 44.0
        let infoHeight: CGFloat = compact ? 0.0 : 40.0
        self.infoLabel.isHidden = compact
        let pinVisible = !self.pinButton.isHidden
        let topBlock = safeTop + 24.0 + titleHeight + 8.0 + subtitleHeight + 16.0
        let cooldownHeight: CGFloat = compact ? 22.0 : 36.0
        let bottomBlock = 12.0 + cooldownHeight + 6.0 + infoHeight + (pinVisible ? 60.0 : 8.0) + safeBottom
        let gridSide = max(0.0, min(width - 2.0 * margin, 320.0, bounds.height - topBlock - bottomBlock))

        self.titleLabel.frame = CGRect(x: margin, y: safeTop + 24.0, width: width - 2.0 * margin, height: titleHeight)
        self.subtitleLabel.frame = CGRect(x: margin, y: self.titleLabel.frame.maxY + 8.0, width: width - 2.0 * margin, height: subtitleHeight)
        self.patternView.frame = CGRect(x: (width - gridSide) / 2.0, y: self.subtitleLabel.frame.maxY + 16.0, width: gridSide, height: gridSide)
        self.cooldownTimerLabel.frame = CGRect(x: margin, y: self.patternView.frame.maxY + 12.0, width: width - 2.0 * margin, height: cooldownHeight)
        self.infoLabel.frame = CGRect(x: margin, y: self.cooldownTimerLabel.frame.maxY + 6.0, width: width - 2.0 * margin, height: infoHeight)
        self.pinButton.frame = CGRect(x: margin, y: bounds.height - safeBottom - 60.0, width: width - 2.0 * margin, height: 44.0)
    }

    public override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // Audit M5: cooldown state must not stick disabled after this
        // screen was covered and re-shown; refresh on every appearance.
        self.patternView.isHidden = false
        self.updateTexts()
        self.refreshCooldown()
    }

    public override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        self.cooldownTimer?.invalidate()
        self.cooldownTimer = nil
        // Audit H2: no drawn path survives being covered/dismissed.
        self.patternView.clear()
    }

    @objc private func cancelPressed() {
        self.pendingPattern = []
        self.patternView.clear()
        self.delegate?.patternLockViewControllerDidCancel(self)
    }

    @objc private func pinButtonPressed() {
        self.pendingPattern = []
        self.patternView.clear()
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
                self.titleLabel.text = PatternLockStrings.patternLockTitle
                self.subtitleLabel.text = PatternLockStrings.drawPattern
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
        // The cooldown gates verification only. Enrollment (enter/confirm
        // new) is reached after PIN authentication in settings and must
        // stay usable even while a verify cooldown is running — that is
        // the forgotten-pattern / corrupt-record recovery path (C2/C3).
        guard self.step == .verifyCurrent else {
            self.patternView.isInputEnabled = !self.isVerifying
            self.cooldownTimerLabel.isHidden = true
            return
        }
        let storeRemaining: Int
        do {
            storeRemaining = try self.store.cooldownRemaining()
        } catch {
            // Attempts state unreadable (Keychain read failure; a corrupt
            // record self-heals in the store). Fail safe: refuse pattern
            // input and say so, instead of enabling unlimited draws or
            // masking it as a wrong pattern (audit C3). The PIN path
            // remains available.
            self.patternView.isInputEnabled = false
            self.cooldownTimerLabel.isHidden = false
            self.cooldownTimerLabel.text = PatternLockStrings.patternUnavailable
            self.cooldownTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                guard let self else { return }
                self.refreshCooldown()
            }
            return
        }
        let localRemaining = Int(max(0.0, ceil(self.localCooldownDeadlineUptime - ProcessInfo.processInfo.systemUptime)))
        let remaining = max(storeRemaining, localRemaining)
        guard remaining > 0 else {
            self.patternView.isInputEnabled = !self.isVerifying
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
        // Audit M7: no extra draws while hashing; they would linger on
        // screen (snapshot leak) and be silently dropped.
        self.patternView.isInputEnabled = false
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
                    self.consecutiveMismatches = 0
                    self.localCooldownDeadlineUptime = 0
                    self.patternView.clear()
                    switch self.mode {
                    case .verify:
                        self.delegate?.patternLockViewControllerDidUnlock(self)
                    case .change:
                        self.step = .enterNew
                        self.updateTexts()
                        self.refreshCooldown()
                    case .setup:
                        // Unreachable: setup never verifies a current
                        // pattern. Defensive — do not unlock on it.
                        self.refreshCooldown()
                    }
                case .failure(let error):
                    if let patternError = error as? PatternLockError, case let .cooldown(remaining) = patternError, remaining > 0 {
                        self.patternView.clear()
                        self.refreshCooldown()
                    } else if let patternError = error as? PatternLockError,
                              patternError == .storageFailure || patternError == .unavailable {
                        // Audit C3: surface storage failure distinctly;
                        // the PIN + settings reset path is the recovery.
                        self.patternView.clear()
                        self.showSubtitleError(PatternLockStrings.patternUnavailable)
                        self.refreshCooldown()
                    } else if let patternError = error as? PatternLockError, patternError == .notEnrolled {
                        self.patternView.clear()
                        self.showSubtitleError(PatternLockStrings.patternUnavailable)
                        self.refreshCooldown()
                    } else {
                        self.consecutiveMismatches += 1
                        if self.consecutiveMismatches >= PatternLockStore.maxFailuresBeforeCooldown {
                            self.localCooldownDeadlineUptime = ProcessInfo.processInfo.systemUptime + PatternLockStore.cooldownSeconds
                        }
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
        // Audit H1: when the host supplies an authorization check
        // (settings), run check + commit as one main-queue unit so a
        // session revocation (delivered on main) cannot interleave, and
        // abort without writing if authorization is gone. The iterated
        // hash runs on main in this path — a one-off settings action,
        // correctness over the brief stall.
        if let shouldCommit = self.shouldCommitPatternChange {
            self.isVerifying = true
            self.patternView.isInputEnabled = false
            guard shouldCommit() else {
                self.isVerifying = false
                self.pendingPattern = []
                self.patternView.clear()
                self.delegate?.patternLockViewControllerDidCancel(self)
                return
            }
            let result: Result<Void, Error> = Result { try self.store.setPattern(pattern) }
            self.isVerifying = false
            switch result {
            case .success:
                self.patternView.clear()
                self.delegate?.patternLockViewControllerDidSetPattern(self)
            case .failure:
                self.patternView.showError()
                self.showSubtitleError(PatternLockStrings.patternUnavailable)
                self.step = .enterNew
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                    self?.patternView.clear()
                    self?.updateTexts()
                    self?.refreshCooldown()
                }
            }
            return
        }
        self.isVerifying = true
        self.patternView.isInputEnabled = false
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
                    self.showSubtitleError(PatternLockStrings.patternUnavailable)
                    self.step = .enterNew
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                        self?.patternView.clear()
                        self?.updateTexts()
                        self?.refreshCooldown()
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
