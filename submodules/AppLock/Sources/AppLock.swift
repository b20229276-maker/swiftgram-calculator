import Foundation
import Darwin
import UIKit
import AsyncDisplayKit // MARK: Swiftgram — pattern host node (H8)
import TelegramCore
import Display
import SwiftSignalKit
import MonotonicTime
import AccountContext
import TelegramPresentationData
import PasscodeUI
import TelegramUIPreferences
import ImageBlur
import FastBlur
import AppLockState
import PassKit
import PasscodeCore
import SGCalculatorGate
import SGPatternLock // MARK: Swiftgram — pattern app lock (H8)

private func isLocked(passcodeSettings: PresentationPasscodeSettings, state: LockState) -> Bool {
    if state.isManuallyLocked {
        return true
    } else if let autolockTimeout = passcodeSettings.autolockTimeout {
        var bootTimestamp: Int32 = 0
        let uptime = getDeviceUptimeSeconds(&bootTimestamp)
        let timestamp = MonotonicTimestamp(bootTimestamp: bootTimestamp, uptime: uptime)
        
        let applicationActivityTimestamp = state.applicationActivityTimestamp
        
        if let applicationActivityTimestamp = applicationActivityTimestamp {
            if timestamp.bootTimestamp != applicationActivityTimestamp.bootTimestamp {
                return true
            }
            if timestamp.uptime >= applicationActivityTimestamp.uptime + autolockTimeout {
                return true
            }
        } else {
            return true
        }
    }
    return false
}

private func getCoveringViewSnaphot(window: Window1) -> UIImage? {
    let scale: CGFloat = 0.5
    let unscaledSize = window.hostView.containerView.frame.size
    return generateImage(CGSize(width: floor(unscaledSize.width * scale), height: floor(unscaledSize.height * scale)), rotatedContext: { size, context in
        context.clear(CGRect(origin: CGPoint(), size: size))
        context.scaleBy(x: scale, y: scale)
        UIGraphicsPushContext(context)

        window.badgeView.alpha = 0.0
        window.forEachViewController({ controller in
            // MARK: Swiftgram — hide the pattern lock screen too, not
            // just the PIN screen, so a drawn pattern path can never
            // leak into the covering-view snapshot / app switcher.
            if controller is PasscodeEntryController || controller is PatternLockAppLockViewController {
                controller.displayNode.alpha = 0.0
            }
            return true
        })
        window.hostView.containerView.drawHierarchy(in: CGRect(origin: CGPoint(), size: unscaledSize), afterScreenUpdates: false)
        window.forEachViewController({ controller in
            if controller is PasscodeEntryController || controller is PatternLockAppLockViewController {
                controller.displayNode.alpha = 1.0
            }
            return true
        })
        window.badgeView.alpha = 1.0
        
        UIGraphicsPopContext()
    }).flatMap(applyScreenshotEffectToImage)
}

private struct AppLockBiometricAuthenticationState {
    private var isApplicationActive = false
    private var isApplicationInForeground = false
    private var pendingRequests = Set<UUID>()
    private(set) var suppressCoveringView = false

    mutating func update(isApplicationActive: Bool, isApplicationInForeground: Bool) {
        if !isApplicationInForeground {
            self.pendingRequests.removeAll()
            self.suppressCoveringView = false
        } else if isApplicationActive {
            self.suppressCoveringView = false
        } else if self.isApplicationActive && self.isApplicationInForeground {
            self.suppressCoveringView = !self.pendingRequests.isEmpty
            self.pendingRequests.removeAll()
        }
        self.isApplicationActive = isApplicationActive
        self.isApplicationInForeground = isApplicationInForeground
    }

    mutating func begin() -> UUID? {
        guard self.isApplicationActive && self.isApplicationInForeground else { return nil }
        let id = UUID()
        self.pendingRequests.insert(id)
        return id
    }

    mutating func end(_ id: UUID) {
        self.pendingRequests.remove(id)
    }
}

public final class AppLockContextImpl: AppLockContext {
    private let rootPath: String
    private let syncQueue = Queue()
    
    private var disposable: Disposable?
    private var autolockTimeoutDisposable: Disposable?
    
    private let applicationBindings: TelegramApplicationBindings
    private let accountManager: AccountManager<TelegramAccountManagerTypes>
    private let presentationDataSignal: Signal<PresentationData, NoError>
    private let window: Window1?
    private let rootController: UIViewController?
    
    private var coveringView: LockedWindowCoveringView?
    private var passcodeController: PasscodeEntryController?
    // MARK: Swiftgram — pattern app lock (H8). The pattern screen is
    // presented FIRST when an app-lock pattern is enrolled (see the
    // lock branch in init). It is a thin ViewController host around
    // the plain PatternLockViewController (Window1.present requires a
    // ContainableController, which a plain UIViewController is not).
    private var sgPatternLockController: PatternLockAppLockViewController?
    private let sgPatternStore = PatternLockStore(scope: .appLock)
    /// Set when the user asks for the PIN from the pattern screen; the
    /// next lock presentation then goes straight to the PIN. Reset by
    /// unlock() — every fresh lock starts pattern-first again.
    private var sgPreferPinEntry = false
    /// The init param, stored so the pattern delegate can re-present
    /// the PIN with the same lock-icon frame.
    private let sgLockIconInitialFrame: () -> CGRect?
    /// Last lock-evaluation values, stored when the pattern screen is
    /// presented so "Use PIN instead" can present the stock PIN
    /// controller with the same challenge data / biometrics.
    private var sgLastChallengeData: PostboxAccessChallengeData?
    private var sgLastPresentationData: PresentationData?
    private var sgLastBiometrics: PasscodeEntryControllerBiometricsMode?
    /// MARK: Swiftgram — calculator-gate ordering. While the gate is
    /// locked the PIN/pattern screen is never presented (calculator
    /// first, always); this observer re-runs the lock evaluation when
    /// the secret code is entered so the lock screen appears then.
    private var sgCalculatorGateUnlockObserver: NSObjectProtocol?
    
    private var timestampRenewTimer: SwiftSignalKit.Timer?
    
    private var currentStateValue: LockState
    private let currentState = Promise<LockState>()
    
    private let autolockTimeout = ValuePromise<Int32?>(nil, ignoreRepeated: true)
    private let autolockReportTimeout = ValuePromise<Int32?>(nil, ignoreRepeated: true)
    
    private let lockStatus = AppLockStatus()
    public var isPasscodeLocked: Signal<Bool, NoError> {
        return self.lockStatus.isPasscodeLocked
    }

    public var isCurrentlyLocked: Signal<Bool, NoError> {
        return self.lockStatus.isCurrentlyLocked
    }
    
    private var lastActiveTimestamp: Double?
    private var lastActiveValue: Bool = false
    private var biometricAuthenticationState = AppLockBiometricAuthenticationState()
    private var suppressAutomaticBiometrics = false
    
    public init(rootPath: String, window: Window1?, rootController: UIViewController?, applicationBindings: TelegramApplicationBindings, accountManager: AccountManager<TelegramAccountManagerTypes>, presentationDataSignal: Signal<PresentationData, NoError>, lockIconInitialFrame: @escaping () -> CGRect?) {
        assert(Queue.mainQueue().isCurrent())
        
        self.applicationBindings = applicationBindings
        self.accountManager = accountManager
        self.presentationDataSignal = presentationDataSignal
        self.rootPath = rootPath
        self.window = window
        self.rootController = rootController
        // MARK: Swiftgram — pattern app lock (H8): keep the lock-icon
        // frame provider so the pattern delegate can re-present the PIN
        // with the same frame.
        self.sgLockIconInitialFrame = lockIconInitialFrame
        
        if let data = try? Data(contentsOf: URL(fileURLWithPath: appLockStatePath(rootPath: self.rootPath))), let current = try? JSONDecoder().decode(LockState.self, from: data) {
            self.currentStateValue = current
        } else {
            self.currentStateValue = LockState()
        }
        self.autolockTimeout.set(self.currentStateValue.autolockTimeout)
        
        self.disposable = (combineLatest(queue: .mainQueue(),
            accountManager.accessChallengeData(),
            accountManager.sharedData(keys: Set([ApplicationSpecificSharedDataKeys.presentationPasscodeSettings])),
            presentationDataSignal,
            applicationBindings.applicationIsActive,
            applicationBindings.applicationInForeground,
            self.currentState.get()
        )
        |> deliverOnMainQueue).startStrict(next: { [weak self] accessChallengeData, sharedData, presentationData, isApplicationActive, isApplicationInForeground, state in
            guard let strongSelf = self else {
                return
            }

            strongSelf.biometricAuthenticationState.update(isApplicationActive: isApplicationActive, isApplicationInForeground: isApplicationInForeground)
            
            let passcodeSettings: PresentationPasscodeSettings = sharedData.entries[ApplicationSpecificSharedDataKeys.presentationPasscodeSettings]?.get(PresentationPasscodeSettings.self) ?? .defaultSettings

            if !isApplicationInForeground {
                strongSelf.suppressAutomaticBiometrics = false
            }
            
            let timestamp = CFAbsoluteTimeGetCurrent()
            var becameActiveRecently = false
            if isApplicationActive {
                if !strongSelf.lastActiveValue {
                    strongSelf.lastActiveValue = true
                    strongSelf.lastActiveTimestamp = timestamp
                    
                    if let data = try? Data(contentsOf: URL(fileURLWithPath: appLockStatePath(rootPath: strongSelf.rootPath))), let current = try? JSONDecoder().decode(LockState.self, from: data) {
                        strongSelf.currentStateValue = current
                    }
                }
                
                if let lastActiveTimestamp = strongSelf.lastActiveTimestamp {
                    if lastActiveTimestamp + 0.5 > timestamp {
                        becameActiveRecently = true
                    }
                }
            } else {
                strongSelf.lastActiveValue = false
            }

            var shouldDisplayCoveringView = false
            var isCurrentlyLocked = false
            
            if !accessChallengeData.data.isLockable {
                if let passcodeController = strongSelf.passcodeController {
                    strongSelf.passcodeController = nil
                    passcodeController.dismiss()
                }
                // MARK: Swiftgram — pattern app lock (H8): dismissal
                // symmetry — whichever lock screen is showing goes away.
                if let patternLockController = strongSelf.sgPatternLockController {
                    strongSelf.sgPatternLockController = nil
                    patternLockController.dismiss()
                }
                
                strongSelf.autolockTimeout.set(nil)
                strongSelf.autolockReportTimeout.set(nil)
            } else {
                if let _ = passcodeSettings.autolockTimeout, !isApplicationActive, !strongSelf.biometricAuthenticationState.suppressCoveringView {
                    shouldDisplayCoveringView = true
                }
                
                if !isApplicationActive {
                    if let autolockTimeout = passcodeSettings.autolockTimeout {
                        strongSelf.autolockReportTimeout.set(autolockTimeout)
                    } else if state.isManuallyLocked {
                        strongSelf.autolockReportTimeout.set(1)
                    } else {
                        strongSelf.autolockReportTimeout.set(nil)
                    }
                } else {
                    strongSelf.autolockReportTimeout.set(nil)
                }
                
                strongSelf.autolockTimeout.set(passcodeSettings.autolockTimeout)
                
                if isLocked(passcodeSettings: passcodeSettings, state: state) {
                    isCurrentlyLocked = true

                    let biometrics: PasscodeEntryControllerBiometricsMode
                    if passcodeSettings.enableBiometrics {
                        biometrics = .enabled(passcodeSettings.biometricsDomainState)
                    } else {
                        biometrics = .none
                    }

                    if CalculatorGate.isGateLocked {
                        // MARK: Swiftgram — calculator first, always.
                        // While the calculator gate is locked, neither
                        // the PIN nor the pattern screen (nor a
                        // biometrics prompt) may appear over it:
                        // dismiss anything presented before a re-gate
                        // and defer presentation until the secret code
                        // is entered, when didUnlockNotification
                        // re-runs this sink. isCurrentlyLocked stays
                        // true above, so nothing downstream treats the
                        // app as unlocked while gated.
                        if let passcodeController = strongSelf.passcodeController {
                            strongSelf.passcodeController = nil
                            passcodeController.dismiss()
                        }
                        if let patternLockController = strongSelf.sgPatternLockController {
                            strongSelf.sgPatternLockController = nil
                            patternLockController.dismiss()
                        }
                    } else if let passcodeController = strongSelf.passcodeController {
                        if becameActiveRecently, !strongSelf.suppressAutomaticBiometrics, case .enabled = biometrics, isApplicationActive {
                            passcodeController.requestBiometrics()
                        }
                        passcodeController.ensureInputFocused()
                    } else if strongSelf.sgPatternLockController == nil {
                        // MARK: Swiftgram — pattern app lock (H8): when
                        // an app-lock pattern is enrolled, present the
                        // pattern screen FIRST; the PIN stays one tap
                        // away ("Use PIN instead" on the pattern screen).
                        // VoiceOver users get the PIN first — pattern
                        // drawing is not VoiceOver-operable. No
                        // auto-biometrics with the pattern screen: the
                        // biometric prompt would fight it; biometrics
                        // still auto-prompt when the user switches to
                        // the PIN screen. The `== nil` guard matters: the
                        // sink re-runs while the pattern screen is
                        // showing, and without it the PIN would be
                        // presented on top of it.
                        if !strongSelf.sgPreferPinEntry, !UIAccessibility.isVoiceOverRunning, strongSelf.sgPatternStore.isEnrolled() {
                            strongSelf.sgPresentPatternLockController(challengeData: accessChallengeData.data, presentationData: presentationData, biometrics: biometrics)
                        } else {
                            strongSelf.sgPresentPasscodeController(challengeData: accessChallengeData.data, presentationData: presentationData, biometrics: biometrics, animated: !becameActiveRecently || strongSelf.suppressAutomaticBiometrics, becameActiveRecently: becameActiveRecently, isApplicationActive: isApplicationActive)
                        }
                    }
                } else if let passcodeController = strongSelf.passcodeController {
                    strongSelf.passcodeController = nil
                    passcodeController.dismiss()
                } else if let patternLockController = strongSelf.sgPatternLockController {
                    // MARK: Swiftgram — pattern app lock (H8): dismissal
                    // symmetry — unlocked while the pattern screen was
                    // showing (e.g. unlock() from the pattern delegate).
                    strongSelf.sgPatternLockController = nil
                    patternLockController.dismiss()
                }
            }
            
            strongSelf.updateTimestampRenewTimer(shouldRun: isApplicationActive && !isCurrentlyLocked)
            strongSelf.lockStatus.update(isPasscodeLocked: isCurrentlyLocked, isApplicationActive: isApplicationActive, isApplicationInForeground: isApplicationInForeground)
            
            if shouldDisplayCoveringView {
                // MARK: Swiftgram - Calculator gate owns window.coveringView
                // until the secret code is entered. AppLock must never
                // replace the gate's view: doing so removes the gate, and
                // AppLock's own clear path would then expose Telegram
                // without the code (background-then-foreground while gated,
                // or a pre-activation lock evaluation at cold launch).
                // The isGateLocked check also covers the window where the
                // gate is re-locked but its view has not been re-installed
                // yet. The PIN/pattern controllers themselves are deferred
                // behind the gate in the locked branch above — calculator
                // first, then lock screen.
                if strongSelf.coveringView == nil, let window = strongSelf.window, !CalculatorGate.isGateLocked, !(window.coveringView is CalculatorGateView) {
                    let coveringView = LockedWindowCoveringView(theme: presentationData.theme)
                    coveringView.updateSnapshot(getCoveringViewSnaphot(window: window))
                    strongSelf.coveringView = coveringView
                    window.coveringView = coveringView
                    
                    if let rootViewController = strongSelf.rootController {
                        if let _ = rootViewController.presentedViewController as? UIActivityViewController {
                        } else if let _ = rootViewController.presentedViewController as? PKPaymentAuthorizationViewController {
                        } else {
                            rootViewController.dismiss(animated: false, completion: nil)
                        }
                    }
                }
            } else {
                if let coveringView = strongSelf.coveringView {
                    strongSelf.coveringView = nil
                    // MARK: Swiftgram — identity check: only clear the
                    // slot if AppLock's own snapshot still owns it.
                    // Clearing unconditionally could remove the
                    // calculator gate (or the data-import splash) and
                    // expose Telegram without the secret code.
                    if strongSelf.window?.coveringView === coveringView {
                        strongSelf.window?.coveringView = nil
                    }
                }
            }
        })
        
        // MARK: Swiftgram — calculator-gate ordering: when the secret
        // code unlocks the gate, re-run the lock evaluation (bumping
        // currentState re-emits into the combineLatest sink above) so a
        // PIN/pattern lock that was deferred behind the calculator is
        // presented immediately after it, never before it.
        self.sgCalculatorGateUnlockObserver = NotificationCenter.default.addObserver(forName: CalculatorGate.didUnlockNotification, object: nil, queue: .main, using: { [weak self] _ in
            guard let strongSelf = self else {
                return
            }
            strongSelf.currentState.set(.single(strongSelf.currentStateValue))
        })

        self.currentState.set(.single(self.currentStateValue))

        self.autolockTimeoutDisposable = (self.autolockTimeout.get()
        |> deliverOnMainQueue).startStrict(next: { [weak self] autolockTimeout in
            self?.updateLockState { state in
                var state = state
                state.autolockTimeout = autolockTimeout
                return state
            }
        })
    }
    
    deinit {
        self.disposable?.dispose()
        self.autolockTimeoutDisposable?.dispose()
        if let sgCalculatorGateUnlockObserver = self.sgCalculatorGateUnlockObserver {
            NotificationCenter.default.removeObserver(sgCalculatorGateUnlockObserver)
        }
    }

    public func beginBiometricAuthentication() -> Disposable {
        assert(Queue.mainQueue().isCurrent())
        guard let id = self.biometricAuthenticationState.begin() else { return EmptyDisposable }
        return ActionDisposable { [weak self] in
            if Queue.mainQueue().isCurrent() {
                self?.biometricAuthenticationState.end(id)
            } else {
                Queue.mainQueue().async { [weak self] in
                    self?.biometricAuthenticationState.end(id)
                }
            }
        }
    }
    
    private func updateTimestampRenewTimer(shouldRun: Bool) {
        if shouldRun {
            if self.timestampRenewTimer == nil { // MARK: Swiftgram
                let timestampRenewTimer = SwiftSignalKit.Timer(timeout: 2.5, repeat: true, completion: { [weak self] in
                    guard let strongSelf = self else {
                        return
                    }
                    strongSelf.updateApplicationActivityTimestamp()
                }, queue: .mainQueue())
                self.timestampRenewTimer = timestampRenewTimer
                timestampRenewTimer.start()
            }
        } else {
            if let timestampRenewTimer = self.timestampRenewTimer {
                self.timestampRenewTimer = nil
                timestampRenewTimer.invalidate()
            }
        }
    }
    
    private func updateApplicationActivityTimestamp() {
        self.updateLockState { state in
            var bootTimestamp: Int32 = 0
            let uptime = getDeviceUptimeSeconds(&bootTimestamp)
            
            var state = state
            state.applicationActivityTimestamp = MonotonicTimestamp(bootTimestamp: bootTimestamp, uptime: uptime)
            return state
        }
    }
    
    private func updateLockState(_ f: @escaping (LockState) -> LockState) {
        Queue.mainQueue().async {
            let updatedState = f(self.currentStateValue)
            if updatedState != self.currentStateValue {
                self.currentStateValue = updatedState
                self.currentState.set(.single(updatedState))
                
                let path = appLockStatePath(rootPath: self.rootPath)
                
                self.syncQueue.async {
                    if let data = try? JSONEncoder().encode(updatedState) {
                        let _ = try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
                    }
                }
            }
        }
    }
    
    public func _internalCrashForPasscodeMigrationTest(isLocked: Bool) throws -> Never {
        var writeError: Error?
        self.syncQueue.sync {
            do {
                let data = try JSONEncoder().encode(LockState(isManuallyLocked: isLocked))
                try data.write(to: URL(fileURLWithPath: appLockStatePath(rootPath: self.rootPath)), options: .atomic)
                abort()
            } catch {
                writeError = error
            }
        }
        throw writeError!
    }

    public var invalidAttempts: Signal<AccessChallengeAttempts?, NoError> {
        return self.currentState.get()
        |> map { state in
            return state.unlockAttempts.flatMap { unlockAttempts in
                return AccessChallengeAttempts(count: unlockAttempts.count, bootTimestamp: unlockAttempts.timestamp.bootTimestamp, uptime: unlockAttempts.timestamp.uptime)
            }
        }
    }
    
    public var autolockDeadline: Signal<Int32?, NoError> {
        return self.autolockReportTimeout.get()
        |> distinctUntilChanged
        |> map { value -> Int32? in
            if let value = value {
                return Int32(Date().timeIntervalSince1970) + value
            } else {
                return nil
            }
        }
    }
    
    public func lock() {
        PasscodeSession.setApplicationAvailable(false)
        self.updateLockState { state in
            // Face ID may still send active events after the user manually locks.
            self.suppressAutomaticBiometrics = true
            var state = state
            state.isManuallyLocked = true
            return state
        }
    }
    
    public func unlock() {
        // MARK: Swiftgram — pattern app lock (H8): a fresh lock starts
        // pattern-first again.
        self.sgPreferPinEntry = false
        self.updateLockState { state in
            var state = state
            
            state.unlockAttempts = nil
            
            state.isManuallyLocked = false
            
            var bootTimestamp: Int32 = 0
            let uptime = getDeviceUptimeSeconds(&bootTimestamp)
            let timestamp = MonotonicTimestamp(bootTimestamp: bootTimestamp, uptime: uptime)
            state.applicationActivityTimestamp = timestamp
            
            return state
        }
    }
    
    public func failedUnlockAttempt() {
        self.updateLockState { state in
            var state = state
            var unlockAttempts = state.unlockAttempts ?? UnlockAttempts(count: 0, timestamp: MonotonicTimestamp(bootTimestamp: 0, uptime: 0))
            
            unlockAttempts.count += 1
            
            var bootTimestamp: Int32 = 0
            let uptime = getDeviceUptimeSeconds(&bootTimestamp)
            let timestamp = MonotonicTimestamp(bootTimestamp: bootTimestamp, uptime: uptime)
            
            unlockAttempts.timestamp = timestamp
            state.unlockAttempts = unlockAttempts
            return state
        }
    }
}

// MARK: Swiftgram — pattern app lock (H8)

extension AppLockContextImpl {
    /// Presents the stock PIN controller. Extracted verbatim from the
    /// lock branch in init so the pattern delegate can re-present it
    /// ("Use PIN instead") with the same challenge data, biometrics
    /// and lock-icon frame.
    private func sgPresentPasscodeController(challengeData: PostboxAccessChallengeData, presentationData: PresentationData, biometrics: PasscodeEntryControllerBiometricsMode, animated: Bool, becameActiveRecently: Bool, isApplicationActive: Bool) {
        // MARK: Swiftgram — calculator first, always: never present the
        // PIN screen (or its biometrics prompt) over the calculator
        // gate. The sink re-runs on gate unlock and presents it then.
        guard !CalculatorGate.isGateLocked else {
            return
        }
        let passcodeController = PasscodeEntryController(applicationBindings: self.applicationBindings, accountManager: self.accountManager, appLockContext: self, presentationData: presentationData, presentationDataSignal: self.presentationDataSignal, statusBarHost: self.window?.statusBarHost, challengeData: challengeData, biometrics: biometrics, arguments: PasscodeEntryControllerPresentationArguments(animated: animated, lockIconInitialFrame: { [weak self] in
            if let lockViewFrame = self?.sgLockIconInitialFrame() {
                return lockViewFrame
            } else {
                return CGRect()
            }
        }))
        if becameActiveRecently, !self.suppressAutomaticBiometrics, isApplicationActive {
            passcodeController.presentationCompleted = { [weak self, weak passcodeController] in
                if case .enabled = biometrics, self?.suppressAutomaticBiometrics == false {
                    passcodeController?.requestBiometrics()
                }
                passcodeController?.ensureInputFocused()
            }
        }
        passcodeController.presentedOverCoveringView = true
        passcodeController.isOpaqueWhenInOverlay = true
        self.passcodeController = passcodeController
        if let rootViewController = self.rootController {
            if let _ = rootViewController.presentedViewController as? UIActivityViewController {
            } else if let _ = rootViewController.presentedViewController as? PKPaymentAuthorizationViewController {
            } else {
                rootViewController.dismiss(animated: false, completion: nil)
            }
        }
        self.window?.present(passcodeController, on: .passcode)
    }

    /// Presents the pattern screen first. The challenge data /
    /// presentation data / biometrics are stored so "Use PIN instead"
    /// can present the stock PIN controller afterwards.
    private func sgPresentPatternLockController(challengeData: PostboxAccessChallengeData, presentationData: PresentationData, biometrics: PasscodeEntryControllerBiometricsMode) {
        // MARK: Swiftgram — calculator first, always (see
        // sgPresentPasscodeController).
        guard !CalculatorGate.isGateLocked else {
            return
        }
        self.sgLastChallengeData = challengeData
        self.sgLastPresentationData = presentationData
        self.sgLastBiometrics = biometrics
        let patternController = PatternLockViewController(scope: .appLock, mode: .verify, allowsCancel: false, showsPinAlternative: true)
        patternController.delegate = self
        let host = PatternLockAppLockViewController(patternController: patternController)
        host.presentedOverCoveringView = true
        host.isOpaqueWhenInOverlay = true
        self.sgPatternLockController = host
        if let rootViewController = self.rootController {
            if let _ = rootViewController.presentedViewController as? UIActivityViewController {
            } else if let _ = rootViewController.presentedViewController as? PKPaymentAuthorizationViewController {
            } else {
                rootViewController.dismiss(animated: false, completion: nil)
            }
        }
        self.window?.present(host, on: .passcode)
    }
}

extension AppLockContextImpl: PatternLockViewControllerDelegate {
    public func patternLockViewControllerDidUnlock(_ controller: PatternLockViewController) {
        // Calculator build (Worker G M8): ignore callbacks from a stale
        // pattern controller -- only the current host's child may unlock.
        // (When AppLock unlocks by another path the sink nils the host,
        // so this also ignores an unlock arriving after unlock.)
        guard self.sgPatternLockController?.patternController === controller else {
            return
        }
        // Same path as a PIN success with no session consumer
        // (PasscodeEntryController.verifyCode): AppLockContext.unlock().
        // No PasscodeSession is minted in that path, and none is minted
        // here either — session-gated actions still need PIN/biometrics
        // afterwards. The sink's unlocked branch also dismisses the
        // host; dismissing here as well is harmless.
        // MARK: Swiftgram — a pattern verify that was in flight when
        // the app re-gated (backgrounded) must not unlock AppLock
        // behind the calculator; the lock is presented again after
        // the secret code and must be satisfied then.
        guard !CalculatorGate.isGateLocked else {
            if let host = self.sgPatternLockController {
                self.sgPatternLockController = nil
                host.dismiss()
            }
            return
        }
        self.unlock()
        if let host = self.sgPatternLockController {
            self.sgPatternLockController = nil
            host.dismiss()
        }
    }

    public func patternLockViewControllerDidSetPattern(_ controller: PatternLockViewController) {
        // Verify mode never enrolls; nothing to do.
    }

    public func patternLockViewControllerDidCancel(_ controller: PatternLockViewController) {
        // Verify mode with allowsCancel: false has no cancel path; the
        // lock screen cannot be dismissed without unlocking.
    }

    public func patternLockViewControllerDidRequestPinUnlock(_ controller: PatternLockViewController) {
        // Calculator build (Worker G M8): stale-controller guard, as in
        // patternLockViewControllerDidUnlock.
        guard let host = self.sgPatternLockController, host.patternController === controller else {
            return
        }
        self.sgPatternLockController = nil
        self.sgPreferPinEntry = true
        // Present the PIN after the host is gone: presenting while a
        // dismissal is in flight races Window1.present.
        host.dismiss { [weak self] in
            guard let self else {
                return
            }
            if let challengeData = self.sgLastChallengeData, let presentationData = self.sgLastPresentationData, let biometrics = self.sgLastBiometrics {
                self.sgPresentPasscodeController(challengeData: challengeData, presentationData: presentationData, biometrics: biometrics, animated: true, becameActiveRecently: true, isApplicationActive: true) // Calculator build (Worker G L2): user just asked for PIN unlock -- auto-prompt biometrics
            }
        }
    }
}

/// Thin ViewController host around the plain PatternLockViewController:
/// Window1.present requires a ContainableController (displayNode,
/// ready, ...), which a plain UIViewController is not. Hosting follows
/// SGSwiftUIController: addChild + insertSubview in loadDisplayNode,
/// frame updates in containerLayoutUpdated, appearance forwarded once
/// via UIKit containment.
private final class PatternLockAppLockViewController: ViewController {
    let patternController: PatternLockViewController
    private var sgPendingAppearance: Bool?

    init(patternController: PatternLockViewController) {
        self.patternController = patternController
        super.init(navigationBarPresentationData: nil)
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // Calculator build (Worker G L1): Telegram/Display calls screen
    // appearance methods itself, so automatic forwarding stays off and
    // appearance is forwarded manually below (same pattern as
    // SGSwiftUIController). Without this the pattern child's
    // viewWillAppear/viewWillDisappear never fired in AppLock, so its
    // cooldown timer/text refresh relied on notifications alone.
    override public var shouldAutomaticallyForwardAppearanceMethods: Bool {
        return false
    }

    private func sgBeginAppearance(_ appearing: Bool, animated: Bool) {
        guard self.sgPendingAppearance != appearing else { return }
        self.patternController.beginAppearanceTransition(appearing, animated: animated)
        self.sgPendingAppearance = appearing
    }

    private func sgEndAppearance(_ appearing: Bool, animated: Bool) {
        if let pending = self.sgPendingAppearance {
            if pending != appearing {
                self.patternController.beginAppearanceTransition(appearing, animated: animated)
            }
            self.patternController.endAppearanceTransition()
            self.sgPendingAppearance = nil
        }
    }

    override public func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        self.sgBeginAppearance(true, animated: animated)
    }

    override public func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        self.sgBeginAppearance(false, animated: animated)
    }

    override public func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        self.sgEndAppearance(true, animated: animated)
    }

    override public func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        self.sgEndAppearance(false, animated: animated)
    }

    override public func loadDisplayNode() {
        self.displayNode = ASDisplayNode()
        self.displayNode.backgroundColor = .black
        self.displayNodeDidLoad()
        self.addChild(self.patternController)
        let patternView = self.patternController.view!
        // Telegram updates the node's bounds and the child's frame
        // independently during transitions; autoresizing would apply
        // the same size delta twice (SGSwiftUIController).
        patternView.autoresizingMask = []
        self.displayNode.view.insertSubview(patternView, at: 0)
        patternView.frame = self.displayNode.bounds
        self.patternController.didMove(toParent: self)
    }

    override public func containerLayoutUpdated(_ layout: ContainerViewLayout, transition: ContainedViewLayoutTransition) {
        super.containerLayoutUpdated(layout, transition: transition)
        transition.updateFrame(view: self.patternController.view, frame: CGRect(origin: .zero, size: layout.size))
    }
}
