import Foundation
import CryptoKit
import CommonCrypto
import Security
import UIKit

// MARK: - Hidden-chats passcode (Android §3.2 H1, H4; Worker 9)
//
// This file owns the passcode that gates the hidden-chats list. It is a
// credential **separate from the stock Telegram app passcode**: the stock
// credential lives in `PasscodeCredentialStore` (`submodules/PasscodeCore`)
// and is the single app-wide lock — reusing its setup/auth UI
// (`applicationPasscodeSetupController`, `settingsPasscodeAuthenticationController`)
// would set or check the *app lock*, not a hidden-chats-only passcode.
// So this file implements its own credential and its own plain-UIKit UI.
//
// Storage: only a salted, iterated hash is ever persisted — never the
// passcode itself. The verifier is PBKDF2-HMAC-SHA256 (100,000 iterations,
// 16-byte random salt, 32-byte output) held in the Keychain
// (`kSecClassGenericPassword`, `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`).
// A second, independently salted PBKDF2 output is the encryption key for the
// hidden-chat list (see `HiddenChatPasscodeCryptor`); the key itself is
// derived in memory at unlock time and **never stored**.
//
// H4 warning (ARSC `0x7f10094b`): the exact text lives on
// `HiddenChatStore.passcodeLossWarning` (Worker 8) and is reused verbatim by
// the setup screen below — it is not duplicated here. Its honest scope:
// deleting + reinstalling wipes the app-group container (list gone); with
// the passcode cryptor active the list is additionally undecryptable
// without the passcode (see `HiddenChatPasscodeCryptor`). There is **no**
// reset path without the passcode: `removePasscode` requires the current
// code. That is the Android behaviour, not an oversight.
//
// NO BIOMETRICS: the APK has no evidence for fingerprint/face unlock for
// hidden chats (inventory §5 — `USE_BIOMETRIC` is only the stock Android
// permission). This file deliberately offers no Face ID / Touch ID path.
// If the user later asks for one, it is a new feature, not a port.
//
// Passcode format: numeric PIN, 4–8 digits. Deliberately narrower than the
// stock alphanumeric passcode: the hidden-chats gate is a quick PIN entry,
// and the numeric keypad keeps the prompt one-handed.

/// Errors from hidden-chats passcode setup / change / removal.
public enum HiddenChatPasscodeError: Error, Equatable {
    /// Fewer than `minimumLength` or more than `maximumLength` digits.
    case invalidLength
    /// Contains a non-digit character.
    case nonNumeric
    /// The supplied current passcode did not verify.
    case wrongCurrentPasscode
    /// No passcode is set (change / remove / verify require one).
    case noPasscodeSet
    /// The prompt is temporarily locked after too many wrong attempts.
    case lockedOut(until: Date)
    /// A Keychain call failed.
    case keychainError(OSStatus)
}

/// Result of a single verification attempt.
public enum HiddenChatPasscodeVerifyResult: Equatable {
    /// Correct code. The session is now unlocked (see `HiddenChatPasscodeManager.isSessionUnlocked`).
    case success
    /// Wrong code. `remainingAttempts` counts down to the lockout.
    case wrong(remainingAttempts: Int)
    /// Too many wrong attempts; retry after `until`.
    case lockedOut(until: Date)
    /// No passcode has been set yet — nothing to verify against.
    case noPasscodeSet
}

// MARK: - Passcode-derived cryptor for the hidden-chat list (Worker 8 hook)

/// `HiddenChatStoreCryptor` (Worker 8, `HiddenChatStore.swift`) driven by the
/// hidden-chats passcode. This is the piece Worker 8's H4 discussion defers
/// to Worker 9 ("plug a passcode-derived cryptor … then forgetting the
/// passcode genuinely makes the list undecryptable").
///
/// States:
/// * `.noPasscode` — no passcode is set; identity transform (the list is
///   stored cleartext, exactly as Worker 8's default). This is the state
///   before the user ever sets a passcode.
/// * `.locked` — a passcode is set but has not been entered this session;
///   `encrypt`/`decrypt` both return `nil`. Per Worker 8's contract,
///   `decrypt == nil` reads as "no hidden chats".
/// * `.unlocked(key)` — AES-GCM with the in-memory key derived from the
///   passcode at unlock time. The key is never persisted.
///
/// WARNING (Worker 8 interaction — FIXED by reviewer R3, 2026-12-07):
/// `HiddenChatStore.writeLocked` used to fall back to cleartext when
/// `encrypt` returned `nil` (`cryptor.encrypt(encoded) ?? encoded`), so a
/// hide/unhide write while `.locked` would silently store the list
/// **unencrypted**. The store now refuses such writes (returns `false`,
/// persists nothing), and `readLocked` returns `[]` instead of decoding
/// the raw blob when `decrypt` returns `nil`. Callers must still never
/// mutate the store while `.locked` — `HiddenChatHideActions`
/// (HiddenChatReveal.swift) prompts for the passcode first — but a missed
/// call site can no longer downgrade the store; it fails safe.
public final class HiddenChatPasscodeCryptor: HiddenChatStoreCryptor, @unchecked Sendable {
    private enum State {
        case noPasscode
        case locked
        case unlocked(key: Data)
    }

    private let lock = NSLock()
    private var state: State = .noPasscode

    public init() {}

    /// True while a passcode-derived key is held in memory.
    public var isUnlocked: Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        if case .unlocked = self.state {
            return true
        }
        return false
    }

    /// True when a passcode exists but the session is locked.
    public var isLocked: Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        if case .locked = self.state {
            return true
        }
        return false
    }

    /// Called by the manager after a successful verify, with the key derived
    /// from the entered passcode. The key is held in memory only.
    public func activate(key: Data) {
        self.lock.lock()
        defer { self.lock.unlock() }
        self.state = .unlocked(key: key)
    }

    /// Drop the in-memory key (app background, explicit lock). The stored
    /// list stays encrypted; it becomes readable again only after the next
    /// successful verify.
    public func deactivate() {
        self.lock.lock()
        defer { self.lock.unlock() }
        if case .unlocked = self.state {
            self.state = .locked
        }
    }

    /// No passcode is set (fresh install, or after `removePasscode`):
    /// identity transform.
    public func setNoPasscode() {
        self.lock.lock()
        defer { self.lock.unlock() }
        self.state = .noPasscode
    }

    /// A passcode exists but the session has not been unlocked yet.
    public func setLocked() {
        self.lock.lock()
        defer { self.lock.unlock() }
        self.state = .locked
    }

    public func encrypt(_ data: Data) -> Data? {
        self.lock.lock()
        defer { self.lock.unlock() }
        switch self.state {
        case .noPasscode:
            return data
        case .locked:
            return nil
        case let .unlocked(key):
            return HiddenChatPasscodeCryptor.seal(data, key: key)
        }
    }

    public func decrypt(_ data: Data) -> Data? {
        self.lock.lock()
        defer { self.lock.unlock() }
        switch self.state {
        case .noPasscode:
            return data
        case .locked:
            return nil
        case let .unlocked(key):
            return HiddenChatPasscodeCryptor.open(data, key: key)
        }
    }

    /// AES-GCM seal; output is the `combined` representation
    /// (nonce ‖ ciphertext ‖ tag) so `open` needs nothing else.
    private static func seal(_ data: Data, key: Data) -> Data? {
        do {
            let sealed = try AES.GCM.seal(data, using: SymmetricKey(data: key))
            return sealed.combined
        } catch {
            return nil
        }
    }

    private static func open(_ data: Data, key: Data) -> Data? {
        do {
            let box = try AES.GCM.SealedBox(combined: data)
            return try AES.GCM.open(box, using: SymmetricKey(data: key))
        } catch {
            return nil
        }
    }
}

// MARK: - Manager

/// Owns the hidden-chats passcode credential: setup / change / verify /
///
/// remove, failed-attempt lockout, and the in-memory unlock session that
/// drives `HiddenChatPasscodeCryptor`.
///
/// Thread safety: safe from any thread (single lock around all state).
/// Keychain record (JSON, one generic-password item):
/// `saltVerify` / `saltEncrypt` (16 random bytes each, base64),
/// `verifier` (PBKDF2 output, base64), `failedAttempts`, `lockoutUntil`
/// (unix time). The passcode itself is never stored, logged, or returned.
public final class HiddenChatPasscodeManager: @unchecked Sendable {

    public static let shared = HiddenChatPasscodeManager()

    public static let minimumLength = 4
    public static let maximumLength = 8
    /// Wrong attempts before the temporary lockout (mirrors the stock
    /// `PasscodeCredentialStore`: 6 attempts → 60 s; this gate uses 5 → 60 s).
    public static let maxFailedAttempts = 5
    /// Lockout duration after `maxFailedAttempts` wrong attempts.
    public static let lockoutDuration: TimeInterval = 60

    /// The cryptor to hand to `HiddenChatStore(accountId:cryptor:)` so the
    /// hidden list is encrypted under the passcode. One instance per
    /// manager; the host constructs the store with this cryptor once and
    /// the manager moves it between `.noPasscode` / `.locked` / `.unlocked`.
    public let cryptor = HiddenChatPasscodeCryptor()

    private struct Record: Codable {
        var saltVerify: Data
        var saltEncrypt: Data
        var verifier: Data
        var failedAttempts: Int
        var lockoutUntil: TimeInterval
    }

    private let keychainService: String
    private let keychainAccount: String
    private let lock = NSLock()
    /// Unix time of the last successful verify. Lets a flow that *just*
    /// authenticated (e.g. the remove-passcode prompt) act on the credential
    /// without the code value being passed around or retained.
    /// Valid for 60 seconds; cleared by `lockSession` and by removal.
    private var lastAuthenticatedAt: TimeInterval = 0

    public init(keychainService: String = "com.swiftgram.hidden-chats.passcode",
                keychainAccount: String = "hidden-chats-passcode-v1") {
        self.keychainService = keychainService
        self.keychainAccount = keychainAccount
        // Restore the cryptor state for this launch: a stored record means
        // a passcode exists and the session starts locked.
        if self.loadRecord() != nil {
            self.cryptor.setLocked()
        } else {
            self.cryptor.setNoPasscode()
        }
    }

    // MARK: - State

    /// True when a hidden-chats passcode has been set.
    public var hasPasscode: Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.loadRecordLocked() != nil
    }

    /// True while the passcode-derived list key is held in memory (i.e. the
    /// passcode was entered successfully since launch / last lock).
    public var isSessionUnlocked: Bool {
        return self.cryptor.isUnlocked || !self.hasPasscode
    }

    /// Seconds remaining on the wrong-attempt lockout, or 0.
    public var lockoutRemainingSeconds: Int {
        self.lock.lock()
        defer { self.lock.unlock() }
        guard let record = self.loadRecordLocked() else {
            return 0
        }
        return max(0, Int(ceil(record.lockoutUntil - Date().timeIntervalSince1970)))
    }

    /// Drop the in-memory key. Call on app background and from an explicit
    /// "Lock hidden chats" action. The next reveal / locked-chat open
    /// prompts for the passcode again.
    public func lockSession() {
        self.lock.lock()
        self.lastAuthenticatedAt = 0
        self.lock.unlock()
        self.cryptor.deactivate()
    }

    // MARK: - Setup / change / remove

    /// Set the passcode for the first time (`currentCode` must be `nil`).
    /// If `store` is supplied and already holds hidden chats, the list is
    /// re-written encrypted under the new passcode — without it, a
    /// pre-existing cleartext list stays cleartext until the next write.
    public func setPasscode(_ newCode: String, currentCode: String? = nil, store: HiddenChatStore? = nil) throws {
        try Self.validateFormat(newCode)
        self.lock.lock()
        defer { self.lock.unlock() }
        if let existing = self.loadRecordLocked() {
            guard let currentCode, self.verifyLocked(currentCode, record: existing) == .success else {
                throw HiddenChatPasscodeError.wrongCurrentPasscode
            }
        } else if currentCode != nil {
            throw HiddenChatPasscodeError.noPasscodeSet
        }
        // Read the list AFTER the current-code verify (which unlocked the
        // cryptor with the old key) and BEFORE activating the new key.
        // Reading before the verify — while `.locked` — returns [] (the
        // store reads locked as "no hidden chats"), and the rewrite below
        // would then wipe the list. (R3 fix, 2026-12-07.)
        let existingIds = store?.hiddenPeerIds()
        let record = try Self.makeRecord(code: newCode)
        try self.saveRecordLocked(record)
        self.cryptor.activate(key: Self.encryptionKey(code: newCode, saltEncrypt: record.saltEncrypt))
        if let store, let existingIds {
            self.rewriteStoreLocked(store, ids: existingIds)
        }
    }

    /// Change the passcode. Requires the old code. If `store` is supplied,
    /// the hidden list is re-encrypted under the new passcode; otherwise a
    /// previously encrypted list becomes unreadable (the old key is gone)
    /// — pass the store whenever one exists.
    public func changePasscode(oldCode: String, newCode: String, store: HiddenChatStore? = nil) throws {
        try Self.validateFormat(newCode)
        self.lock.lock()
        defer { self.lock.unlock() }
        guard let existing = self.loadRecordLocked() else {
            throw HiddenChatPasscodeError.noPasscodeSet
        }
        guard self.verifyLocked(oldCode, record: existing) == .success else {
            throw HiddenChatPasscodeError.wrongCurrentPasscode
        }
        // Read AFTER the verify (cryptor unlocked with the old key) and
        // BEFORE activating the new key — same ordering hazard as
        // `setPasscode` (R3 fix, 2026-12-07). The setup UI pre-verifies
        // the old code before calling here, but this method must be safe
        // on its own.
        let existingIds = store?.hiddenPeerIds()
        let record = try Self.makeRecord(code: newCode)
        try self.saveRecordLocked(record)
        self.cryptor.activate(key: Self.encryptionKey(code: newCode, saltEncrypt: record.saltEncrypt))
        if let store, let existingIds {
            self.rewriteStoreLocked(store, ids: existingIds)
        }
    }

    /// Remove the passcode entirely. Requires the current code — there is
    /// deliberately no "forgot passcode" reset (H4: forgetting the passcode
    /// means delete + reinstall). If `store` is supplied, the hidden list
    /// is re-written cleartext so it stays readable; without it, an
    /// encrypted list is orphaned (unreadable, though its chats are not
    /// deleted — they reappear only after a reinstall wipes the store).
    public func removePasscode(currentCode: String, store: HiddenChatStore? = nil) throws {
        self.lock.lock()
        defer { self.lock.unlock() }
        guard let existing = self.loadRecordLocked() else {
            throw HiddenChatPasscodeError.noPasscodeSet
        }
        guard self.verifyLocked(currentCode, record: existing) == .success else {
            throw HiddenChatPasscodeError.wrongCurrentPasscode
        }
        try self.removeRecordLocked(store: store)
    }

    /// Remove the passcode after the user authenticated moments ago in the
    /// same flow (the remove-passcode prompt). The session must be unlocked
    /// and the last successful verify must be within 60 seconds; otherwise
    /// this throws `wrongCurrentPasscode` and the caller must prompt again.
    /// The code value itself is never passed or retained by the caller.
    public func removePasscodeAfterAuthentication(store: HiddenChatStore? = nil) throws {
        self.lock.lock()
        defer { self.lock.unlock() }
        guard self.loadRecordLocked() != nil else {
            throw HiddenChatPasscodeError.noPasscodeSet
        }
        let now = Date().timeIntervalSince1970
        guard self.cryptor.isUnlocked, now - self.lastAuthenticatedAt <= 60 else {
            throw HiddenChatPasscodeError.wrongCurrentPasscode
        }
        try self.removeRecordLocked(store: store)
    }

    /// Shared removal body. Caller holds `lock` and has already authorised
    /// the removal (current code, or a fresh authentication).
    private func removeRecordLocked(store: HiddenChatStore?) throws {
        let existingIds = store?.hiddenPeerIds()
        try self.deleteRecordLocked()
        self.lastAuthenticatedAt = 0
        self.cryptor.setNoPasscode()
        if let store, let existingIds {
            self.rewriteStoreLocked(store, ids: existingIds)
        }
    }

    // MARK: - Verify

    /// Verify one attempt. On success the session unlocks (the list key is
    /// derived and the cryptor activated) and the failure counter resets.
    /// On a wrong code the counter increments; at `maxFailedAttempts` the
    /// gate locks for `lockoutDuration`.
    @discardableResult
    public func verify(_ code: String) -> HiddenChatPasscodeVerifyResult {
        self.lock.lock()
        defer { self.lock.unlock() }
        guard var record = self.loadRecordLocked() else {
            return .noPasscodeSet
        }
        return self.verifyLocked(code, record: &record)
    }

    private func verifyLocked(_ code: String, record: inout Record) -> HiddenChatPasscodeVerifyResult {
        let now = Date().timeIntervalSince1970
        if record.lockoutUntil > now {
            return .lockedOut(until: Date(timeIntervalSince1970: record.lockoutUntil))
        }
        guard let candidate = Self.derive(code: code, salt: record.saltVerify),
              Self.constantTimeEqual(candidate, record.verifier) else {
            record.failedAttempts += 1
            if record.failedAttempts >= Self.maxFailedAttempts {
                record.failedAttempts = 0
                record.lockoutUntil = now + Self.lockoutDuration
                try? self.saveRecordLocked(record)
                return .lockedOut(until: Date(timeIntervalSince1970: record.lockoutUntil))
            }
            try? self.saveRecordLocked(record)
            return .wrong(remainingAttempts: Self.maxFailedAttempts - record.failedAttempts)
        }
        record.failedAttempts = 0
        record.lockoutUntil = 0
        try? self.saveRecordLocked(record)
        self.lastAuthenticatedAt = now
        // Success: derive the list key (never stored) and unlock the cryptor.
        // verifyLocked(code:record:) (non-inout overload) delegates here, so
        // this also covers set/change/remove's internal checks.
        self.cryptor.activate(key: Self.encryptionKey(code: code, saltEncrypt: record.saltEncrypt))
        return .success
    }

    private func verifyLocked(_ code: String, record: Record) -> HiddenChatPasscodeVerifyResult {
        var mutable = record
        return self.verifyLocked(code, record: &mutable)
    }

    // MARK: - Key derivation / validation

    private static let pbkdf2Iterations = 100_000
    private static let saltLength = 16
    private static let derivedKeyLength = 32

    private static func validateFormat(_ code: String) throws {
        guard code.count >= minimumLength, code.count <= maximumLength else {
            throw HiddenChatPasscodeError.invalidLength
        }
        guard code.allSatisfy({ $0.isNumber && $0.isASCII }) else {
            throw HiddenChatPasscodeError.nonNumeric
        }
    }

    private static func makeRecord(code: String) throws -> Record {
        guard let saltVerify = Self.randomSalt(), let saltEncrypt = Self.randomSalt(),
              let verifier = Self.derive(code: code, salt: saltVerify) else {
            throw HiddenChatPasscodeError.keychainError(errSecInternalError)
        }
        return Record(saltVerify: saltVerify, saltEncrypt: saltEncrypt, verifier: verifier, failedAttempts: 0, lockoutUntil: 0)
    }

    private static func encryptionKey(code: String, saltEncrypt: Data) -> Data {
        return Self.derive(code: code, salt: saltEncrypt) ?? Data()
    }

    private static func derive(code: String, salt: Data) -> Data? {
        guard let password = code.data(using: .utf8) else {
            return nil
        }
        var derived = Data(count: derivedKeyLength)
        let status = derived.withUnsafeMutableBytes { derivedBytes in
            password.withUnsafeBytes { passwordBytes in
                salt.withUnsafeBytes { saltBytes in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        passwordBytes.baseAddress?.assumingMemoryBound(to: Int8.self), password.count,
                        saltBytes.baseAddress?.assumingMemoryBound(to: UInt8.self), salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        UInt32(pbkdf2Iterations),
                        derivedBytes.baseAddress?.assumingMemoryBound(to: UInt8.self), derivedKeyLength
                    )
                }
            }
        }
        return status == kCCSuccess ? derived : nil
    }

    private static func randomSalt() -> Data? {
        var salt = Data(count: saltLength)
        let status = salt.withUnsafeMutableBytes { bytes in
            SecRandomCopyBytes(kSecRandomDefault, saltLength, bytes.baseAddress!.assumingMemoryBound(to: UInt8.self))
        }
        return status == errSecSuccess ? salt : nil
    }

    /// Constant-time equality: no early exit on the first differing byte.
    private static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else {
            return false
        }
        var diff: UInt8 = 0
        for (a, b) in zip(lhs, rhs) {
            diff |= a ^ b
        }
        return diff == 0
    }

    // MARK: - Store rewrite helper

    /// Re-write a hidden set under the cryptor's current state (encrypted
    /// when unlocked, cleartext when no passcode). Caller must hold `lock`
    /// and have already moved the cryptor to the desired state. A single
    /// `replaceAll` write (R3): the old `removeAll` + per-id `add` loop
    /// left the store empty on disk if any add was refused.
    private func rewriteStoreLocked(_ store: HiddenChatStore, ids: [Int64]) {
        _ = store.replaceAll(peerIdValues: ids)
    }

    // MARK: - Keychain

    private func baseQuery() -> [String: Any] {
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: self.keychainService,
            kSecAttrAccount as String: self.keychainAccount,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
    }

    private func loadRecord() -> Record? {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.loadRecordLocked()
    }

    private func loadRecordLocked() -> Record? {
        var query = self.baseQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else {
            return nil
        }
        return try? JSONDecoder().decode(Record.self, from: data)
    }

    private func saveRecordLocked(_ record: Record) throws {
        guard let data = try? JSONEncoder().encode(record) else {
            throw HiddenChatPasscodeError.keychainError(errSecInternalError)
        }
        let attributes: [String: Any] = [kSecValueData as String: data]
        let query = self.baseQuery()
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = self.baseQuery()
            addQuery[kSecValueData as String] = data
            status = SecItemAdd(addQuery as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw HiddenChatPasscodeError.keychainError(status)
        }
    }

    private func deleteRecordLocked() throws {
        let status = SecItemDelete(self.baseQuery() as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw HiddenChatPasscodeError.keychainError(status)
        }
    }
}

// MARK: - Prompt UI (plain UIKit; no Display / ASDK dependency)
//
// The stock passcode screens (`PasscodeSetupController`,
// `PasscodeAuthenticationController`) are bound to the single app-wide
// credential and cannot be reused for this separate credential, so the
// prompt is a small self-contained UIKit controller: secure numeric field,
// dot display, Unlock / Cancel. Hosts present it modally.

public enum HiddenChatPasscodePromptResult {
    /// The entered code verified; the session is unlocked.
    case authenticated
    /// The user dismissed the prompt without authenticating.
    case cancelled
}

/// One-shot passcode prompt. Presents the numeric keypad on appear.
public final class HiddenChatPasscodePromptViewController: UIViewController {

    private let manager: HiddenChatPasscodeManager
    private let completion: (HiddenChatPasscodePromptResult) -> Void

    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let dotsLabel = UILabel()
    private let errorLabel = UILabel()
    private let codeField = UITextField()
    private let unlockButton = UIButton(type: .system)
    private let cancelButton = UIButton(type: .system)

    public init(manager: HiddenChatPasscodeManager = .shared,
                title: String = "Hidden Chats",
                subtitle: String? = "Enter the hidden-chats passcode",
                completion: @escaping (HiddenChatPasscodePromptResult) -> Void) {
        self.manager = manager
        self.completion = completion
        super.init(nibName: nil, bundle: nil)
        self.modalPresentationStyle = .formSheet
        self.titleLabel.text = title
        self.subtitleLabel.text = subtitle
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override public func viewDidLoad() {
        super.viewDidLoad()
        self.view.backgroundColor = .systemBackground

        self.titleLabel.font = .preferredFont(forTextStyle: .headline)
        self.titleLabel.textAlignment = .center
        self.subtitleLabel.font = .preferredFont(forTextStyle: .subheadline)
        self.subtitleLabel.textColor = .secondaryLabel
        self.subtitleLabel.textAlignment = .center
        self.subtitleLabel.numberOfLines = 0
        self.dotsLabel.font = .systemFont(ofSize: 28)
        self.dotsLabel.textAlignment = .center
        self.dotsLabel.text = ""
        self.errorLabel.font = .preferredFont(forTextStyle: .footnote)
        self.errorLabel.textColor = .systemRed
        self.errorLabel.textAlignment = .center
        self.errorLabel.numberOfLines = 0

        self.codeField.isSecureTextEntry = true
        self.codeField.keyboardType = .numberPad
        self.codeField.textAlignment = .center
        self.codeField.font = .systemFont(ofSize: 28)
        self.codeField.addTarget(self, action: #selector(self.codeChanged), for: .editingChanged)
        // The field itself is invisible (dots carry the display); it only
        // owns the keyboard and the secure text.
        self.codeField.textColor = .clear
        self.codeField.tintColor = .clear

        self.unlockButton.setTitle("Unlock", for: .normal)
        self.unlockButton.titleLabel?.font = .preferredFont(forTextStyle: .headline)
        self.unlockButton.addTarget(self, action: #selector(self.unlockPressed), for: .touchUpInside)
        self.cancelButton.setTitle("Cancel", for: .normal)
        self.cancelButton.addTarget(self, action: #selector(self.cancelPressed), for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [
            self.titleLabel, self.subtitleLabel, self.dotsLabel,
            self.codeField, self.errorLabel, self.unlockButton, self.cancelButton,
        ])
        stack.axis = .vertical
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        self.view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: self.view.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: self.view.trailingAnchor, constant: -24),
            stack.centerYAnchor.constraint(equalTo: self.view.centerYAnchor),
        ])
        self.updateLockoutLabel()
    }

    override public func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if self.manager.lockoutRemainingSeconds == 0 {
            self.codeField.becomeFirstResponder()
        }
    }

    @objc private func codeChanged() {
        let count = self.codeField.text?.count ?? 0
        self.dotsLabel.text = String(repeating: "●", count: count)
        if count >= HiddenChatPasscodeManager.maximumLength {
            self.unlockPressed()
        }
    }

    @objc private func unlockPressed() {
        let code = self.codeField.text ?? ""
        switch self.manager.verify(code) {
        case .success:
            self.completion(.authenticated)
            self.dismiss(animated: true)
        case let .wrong(remaining):
            self.errorLabel.text = "Wrong passcode — \(remaining) attempt\(remaining == 1 ? "" : "s") left."
            self.codeField.text = ""
            self.dotsLabel.text = ""
        case let .lockedOut(until):
            self.errorLabel.text = "Too many wrong attempts. Try again at \(Self.timeFormatter.string(from: until))."
            self.codeField.text = ""
            self.dotsLabel.text = ""
            self.codeField.resignFirstResponder()
            self.updateLockoutLabel()
        case .noPasscodeSet:
            self.errorLabel.text = "No passcode is set."
        }
    }

    @objc private func cancelPressed() {
        self.completion(.cancelled)
        self.dismiss(animated: true)
    }

    private func updateLockoutLabel() {
        let remaining = self.manager.lockoutRemainingSeconds
        self.unlockButton.isEnabled = remaining == 0
        self.codeField.isEnabled = remaining == 0
        if remaining > 0 {
            self.errorLabel.text = "Locked after too many wrong attempts. Try again in \(remaining)s."
        }
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.timeStyle = .short
        return formatter
    }()
}

/// Setup / change flow: enter the new code, confirm it, then commit.
/// The H4 warning is shown verbatim (from `HiddenChatStore`) on first
/// setup, above the entry field — the user must see it before choosing a
/// code they cannot recover.
///
/// Change flow phases: current code → new code → confirm new code. The
/// current code is held in memory only for the duration of the flow and is
/// cleared on success, cancel, or dismiss, so it never outlives the screen.
public final class HiddenChatPasscodeSetupViewController: UIViewController {

    public enum Mode {
        /// First-time setup; no current code required.
        case setup
        /// Change; the old code is verified before the new one is accepted.
        case change
    }

    public enum SetupResult {
        case done
        case cancelled
    }

    private let manager: HiddenChatPasscodeManager
    private let mode: Mode
    private let store: HiddenChatStore?
    private let completion: (SetupResult) -> Void

    private var phase: Phase = .enterNew
    private var currentCode: String?
    private var newCode: String?

    private enum Phase {
        /// New code (setup) or current code (change, first step).
        case enterNew
        /// Confirm the new code.
        case confirmNew
    }

    private let titleLabel = UILabel()
    private let warningLabel = UILabel()
    private let promptLabel = UILabel()
    private let dotsLabel = UILabel()
    private let errorLabel = UILabel()
    private let codeField = UITextField()
    private let nextButton = UIButton(type: .system)
    private let cancelButton = UIButton(type: .system)

    public init(manager: HiddenChatPasscodeManager = .shared,
                mode: Mode,
                store: HiddenChatStore? = nil,
                completion: @escaping (SetupResult) -> Void) {
        self.manager = manager
        self.mode = mode
        self.store = store
        self.completion = completion
        super.init(nibName: nil, bundle: nil)
        self.modalPresentationStyle = .formSheet
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override public func viewDidLoad() {
        super.viewDidLoad()
        self.view.backgroundColor = .systemBackground

        self.titleLabel.font = .preferredFont(forTextStyle: .headline)
        self.titleLabel.textAlignment = .center
        self.titleLabel.text = self.mode == .setup ? "Set Hidden-Chats Passcode" : "Change Hidden-Chats Passcode"
        self.warningLabel.font = .preferredFont(forTextStyle: .footnote)
        self.warningLabel.textColor = .secondaryLabel
        self.warningLabel.textAlignment = .center
        self.warningLabel.numberOfLines = 0
        // H4, verbatim from Worker 8's store — shown only on first setup.
        self.warningLabel.text = self.mode == .setup ? HiddenChatStore.passcodeLossWarning : nil
        self.promptLabel.font = .preferredFont(forTextStyle: .subheadline)
        self.promptLabel.textAlignment = .center
        self.promptLabel.numberOfLines = 0
        self.dotsLabel.font = .systemFont(ofSize: 28)
        self.dotsLabel.textAlignment = .center
        self.errorLabel.font = .preferredFont(forTextStyle: .footnote)
        self.errorLabel.textColor = .systemRed
        self.errorLabel.textAlignment = .center
        self.errorLabel.numberOfLines = 0

        self.codeField.isSecureTextEntry = true
        self.codeField.keyboardType = .numberPad
        self.codeField.textColor = .clear
        self.codeField.tintColor = .clear
        self.codeField.addTarget(self, action: #selector(self.codeChanged), for: .editingChanged)

        self.nextButton.titleLabel?.font = .preferredFont(forTextStyle: .headline)
        self.nextButton.addTarget(self, action: #selector(self.nextPressed), for: .touchUpInside)
        self.cancelButton.setTitle("Cancel", for: .normal)
        self.cancelButton.addTarget(self, action: #selector(self.cancelPressed), for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [
            self.titleLabel, self.warningLabel, self.promptLabel, self.dotsLabel,
            self.codeField, self.errorLabel, self.nextButton, self.cancelButton,
        ])
        stack.axis = .vertical
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        self.view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: self.view.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: self.view.trailingAnchor, constant: -24),
            stack.centerYAnchor.constraint(equalTo: self.view.centerYAnchor),
        ])
        self.updatePhaseUI()
    }

    override public func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        self.codeField.becomeFirstResponder()
    }

    override public func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        self.clearHeldCodes()
    }

    private func clearHeldCodes() {
        self.currentCode = nil
        self.newCode = nil
    }

    private func updatePhaseUI() {
        switch self.phase {
        case .enterNew:
            if self.mode == .change, self.currentCode == nil {
                self.promptLabel.text = "Enter your current passcode"
            } else {
                self.promptLabel.text = "Enter a new passcode (\(HiddenChatPasscodeManager.minimumLength)–\(HiddenChatPasscodeManager.maximumLength) digits)"
            }
            self.nextButton.setTitle("Next", for: .normal)
        case .confirmNew:
            self.promptLabel.text = "Enter the new passcode again to confirm"
            self.nextButton.setTitle("Save", for: .normal)
        }
    }

    private func clearEntry() {
        self.codeField.text = ""
        self.dotsLabel.text = ""
    }

    private static func isValidCode(_ code: String) -> Bool {
        return code.count >= HiddenChatPasscodeManager.minimumLength
            && code.count <= HiddenChatPasscodeManager.maximumLength
            && code.allSatisfy({ $0.isNumber && $0.isASCII })
    }

    @objc private func codeChanged() {
        let count = self.codeField.text?.count ?? 0
        self.dotsLabel.text = String(repeating: "●", count: count)
    }

    @objc private func nextPressed() {
        let code = self.codeField.text ?? ""
        switch self.phase {
        case .enterNew:
            if self.mode == .change, self.currentCode == nil {
                // Step 1 of change: verify the current code.
                switch self.manager.verify(code) {
                case .success:
                    self.currentCode = code
                    self.clearEntry()
                    self.errorLabel.text = ""
                    self.updatePhaseUI()
                case let .wrong(remaining):
                    self.errorLabel.text = "Wrong passcode — \(remaining) attempt\(remaining == 1 ? "" : "s") left."
                    self.clearEntry()
                case let .lockedOut(until):
                    self.errorLabel.text = "Too many wrong attempts. Try again at \(until)."
                    self.clearEntry()
                case .noPasscodeSet:
                    self.errorLabel.text = "No passcode is set."
                }
                return
            }
            guard Self.isValidCode(code) else {
                self.errorLabel.text = "Use \(HiddenChatPasscodeManager.minimumLength)–\(HiddenChatPasscodeManager.maximumLength) digits."
                return
            }
            self.newCode = code
            self.phase = .confirmNew
            self.clearEntry()
            self.errorLabel.text = ""
            self.updatePhaseUI()
        case .confirmNew:
            guard let newCode = self.newCode, newCode == code else {
                self.errorLabel.text = "Passcodes do not match. Start again."
                self.newCode = nil
                self.phase = .enterNew
                self.clearEntry()
                self.updatePhaseUI()
                return
            }
            do {
                if self.mode == .setup {
                    try self.manager.setPasscode(newCode, store: self.store)
                } else if let currentCode = self.currentCode {
                    try self.manager.changePasscode(oldCode: currentCode, newCode: newCode, store: self.store)
                } else {
                    throw HiddenChatPasscodeError.noPasscodeSet
                }
                self.clearHeldCodes()
                self.completion(.done)
                self.dismiss(animated: true)
            } catch HiddenChatPasscodeError.wrongCurrentPasscode {
                self.errorLabel.text = "The current passcode changed. Start again."
                self.clearHeldCodes()
                self.phase = .enterNew
                self.clearEntry()
                self.updatePhaseUI()
            } catch {
                self.errorLabel.text = "Could not save the passcode. Try again."
            }
        }
    }

    @objc private func cancelPressed() {
        self.clearHeldCodes()
        self.completion(.cancelled)
        self.dismiss(animated: true)
    }
}
