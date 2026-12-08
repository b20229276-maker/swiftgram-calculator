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
    /// Rewriting a hidden list under the new credential failed (or a
    /// list was unreadable); the previous credential was restored and
    /// nothing was orphaned (audit 08-F2/F5).
    case storeRewriteFailed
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

    /// Legacy cleartext arrays are honoured only with no passcode (08-F6).
    public var allowsLegacyCleartext: Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        if case .noPasscode = self.state {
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
    /// When the session was unlocked; sessions expire (08-F3).
    private var unlockedAt: TimeInterval = 0
    private var backgroundObserver: NSObjectProtocol?
    /// Max unlocked-session age before re-lock (audit 08-F3).
    public static let sessionMaxAge: TimeInterval = 900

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
        // Audit 08-F3: re-lock on backgrounding. Registered here so every
        // process that touches the manager gets it, without depending on
        // AppDelegate (calculator-gate re-entry hook is still requested
        // from the coordinator for the in-process cover path).
        self.backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil
        ) { [weak self] _ in
            self?.lockSession()
            HiddenChatLockManager.shared.lockAllSessions()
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
        if !self.hasPasscode {
            return true
        }
        guard self.cryptor.isUnlocked else {
            return false
        }
        self.lock.lock()
        let age = Date().timeIntervalSince1970 - self.unlockedAt
        self.lock.unlock()
        if age > Self.sessionMaxAge {
            self.lockSession()
            return false
        }
        return true
    }

    /// Seconds remaining on the wrong-attempt lockout, or 0.
    public var lockoutRemainingSeconds: Int {
        self.lock.lock()
        defer { self.lock.unlock() }
        guard let record = self.loadRecordLocked() else {
            return 0
        }
        // Clamp before Int(...) (deep-01 R3 / deep-04 M9): a corrupt or
        // tampered record with a huge/non-finite lockoutUntil must not
        // trap when the prompt appears. Real lockouts are 60 s; one day
        // is a generous ceiling for display.
        let remaining = ceil(record.lockoutUntil - Date().timeIntervalSince1970)
        guard remaining.isFinite else {
            return remaining > 0 ? 86_400 : 0
        }
        return Int(min(86_400, max(0, remaining)))
    }

    /// Drop the in-memory key. Call on app background and from an explicit
    /// "Lock hidden chats" action. The next reveal / locked-chat open
    /// prompts for the passcode again.
    public func lockSession() {
        self.lock.lock()
        self.lastAuthenticatedAt = 0
        self.unlockedAt = 0
        self.lock.unlock()
        self.cryptor.deactivate()
    }

    // MARK: - Setup / change / remove

    /// Set the passcode for the first time (`currentCode` must be `nil`).
    /// If `store` is supplied and already holds hidden chats, the list is
    /// re-written encrypted under the new passcode — without it, a
    /// pre-existing cleartext list stays cleartext until the next write.
    /// All stores a credential change must rewrite: the caller's store
    /// plus every account with a stored list/filter index (08-F2).
    /// Caller holds `lock`. Stores are built with this manager's cryptor.
    private func allStoresLocked(primary: HiddenChatStore?) -> [HiddenChatStore] {
        var byAccount: [Int64: HiddenChatStore] = [:]
        if let primary {
            byAccount[primary.accountId] = primary
        }
        for accountId in HiddenChatStore.allAccountIds() where byAccount[accountId] == nil {
            byAccount[accountId] = HiddenChatStore(accountId: accountId, cryptor: self.cryptor)
        }
        return byAccount.values.sorted { $0.accountId < $1.accountId }
    }

    /// Snapshot every store's ids under the CURRENT cryptor state.
    /// Throws instead of returning [] for an unreadable blob, so a
    /// rewrite can never silently wipe/orphan a list (08-F2/F5). The
    /// filter index is the fallback id source when the reveal blob is
    /// absent (index-only state).
    private func snapshotLocked(stores: [HiddenChatStore]) throws -> [(store: HiddenChatStore, ids: [Int64])] {
        var result: [(store: HiddenChatStore, ids: [Int64])] = []
        for store in stores {
            if store.hasUnreadableStoredList() {
                throw HiddenChatPasscodeError.storeRewriteFailed
            }
            let revealIds = store.hiddenPeerIds()
            let ids = revealIds.isEmpty ? Array(store.hiddenPeerIdSet()).sorted() : revealIds
            result.append((store, ids))
        }
        return result
    }

    /// Rewrite all snapshots under the cryptor's current state.
    /// Returns false on the first refused write.
    private func rewriteAllLocked(_ snapshots: [(store: HiddenChatStore, ids: [Int64])]) -> Bool {
        for snapshot in snapshots {
            if !snapshot.store.replaceAll(peerIdValues: snapshot.ids) {
                return false
            }
        }
        return true
    }

    /// Set the passcode for the first time (`currentCode` must be `nil`
    /// unless a passcode already exists). ALL accounts' lists are
    /// re-encrypted, not just `store`'s (08-F2). On any rewrite failure
    /// the previous credential/state is restored and
    /// `storeRewriteFailed` is thrown (08-F5).
    public func setPasscode(_ newCode: String, currentCode: String? = nil, store: HiddenChatStore? = nil) throws {
        try Self.validateFormat(newCode)
        self.lock.lock()
        defer { self.lock.unlock() }
        let existing = self.loadRecordLocked()
        if let existing {
            guard let currentCode, self.verifyLocked(currentCode, record: existing) == .success else {
                throw HiddenChatPasscodeError.wrongCurrentPasscode
            }
        } else if currentCode != nil {
            throw HiddenChatPasscodeError.noPasscodeSet
        }
        let snapshots = try self.snapshotLocked(stores: self.allStoresLocked(primary: store))
        let record = try Self.makeRecord(code: newCode)
        let newKey = try Self.encryptionKey(code: newCode, saltEncrypt: record.saltEncrypt)
        try self.saveRecordLocked(record)
        self.cryptor.activate(key: newKey)
        self.unlockedAt = Date().timeIntervalSince1970
        if !self.rewriteAllLocked(snapshots) {
            // Roll back: restore previous record + cryptor, rewrite back.
            if let existing {
                try? self.saveRecordLocked(existing)
                if let currentCode, let oldKey = try? Self.encryptionKey(code: currentCode, saltEncrypt: existing.saltEncrypt) {
                    self.cryptor.activate(key: oldKey)
                } else {
                    self.cryptor.setLocked()
                }
            } else {
                try? self.deleteRecordLocked()
                self.cryptor.setNoPasscode()
            }
            _ = self.rewriteAllLocked(snapshots)
            throw HiddenChatPasscodeError.storeRewriteFailed
        }
    }

    /// Change the passcode. Requires the old code. ALL accounts' lists
    /// are re-encrypted (08-F2); failure rolls back (08-F5).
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
        let snapshots = try self.snapshotLocked(stores: self.allStoresLocked(primary: store))
        let record = try Self.makeRecord(code: newCode)
        let newKey = try Self.encryptionKey(code: newCode, saltEncrypt: record.saltEncrypt)
        try self.saveRecordLocked(record)
        self.cryptor.activate(key: newKey)
        self.unlockedAt = Date().timeIntervalSince1970
        if !self.rewriteAllLocked(snapshots) {
            try? self.saveRecordLocked(existing)
            if let oldKey = try? Self.encryptionKey(code: oldCode, saltEncrypt: existing.saltEncrypt) {
                self.cryptor.activate(key: oldKey)
                _ = self.rewriteAllLocked(snapshots)
            } else {
                self.cryptor.setLocked()
            }
            throw HiddenChatPasscodeError.storeRewriteFailed
        }
    }

    /// Remove the passcode entirely. Requires the current code — no
    /// "forgot passcode" reset (H4). ALL accounts' lists are rewritten
    /// cleartext (08-F2); failure restores the record (08-F5).
    public func removePasscode(currentCode: String, store: HiddenChatStore? = nil) throws {
        self.lock.lock()
        defer { self.lock.unlock() }
        guard let existing = self.loadRecordLocked() else {
            throw HiddenChatPasscodeError.noPasscodeSet
        }
        guard self.verifyLocked(currentCode, record: existing) == .success else {
            throw HiddenChatPasscodeError.wrongCurrentPasscode
        }
        try self.removeRecordLocked(store: store, existing: existing, currentCode: currentCode)
    }

    /// Remove after a fresh authentication in the same flow (<=60 s,
    /// non-negative elapsed — audit 08-F12).
    public func removePasscodeAfterAuthentication(store: HiddenChatStore? = nil) throws {
        self.lock.lock()
        defer { self.lock.unlock() }
        guard let existing = self.loadRecordLocked() else {
            throw HiddenChatPasscodeError.noPasscodeSet
        }
        let elapsed = Date().timeIntervalSince1970 - self.lastAuthenticatedAt
        guard self.cryptor.isUnlocked, elapsed >= 0, elapsed <= 60 else {
            throw HiddenChatPasscodeError.wrongCurrentPasscode
        }
        try self.removeRecordLocked(store: store, existing: existing, currentCode: nil)
    }

    /// Shared removal. Snapshots first, rewrites cleartext, and only
    /// then deletes the record; on rewrite failure the encrypted lists
    /// and the record are restored (08-F5 ordering).
    private func removeRecordLocked(store: HiddenChatStore?, existing: Record, currentCode: String?) throws {
        let snapshots = try self.snapshotLocked(stores: self.allStoresLocked(primary: store))
        self.cryptor.setNoPasscode()
        if !self.rewriteAllLocked(snapshots) {
            // Restore encrypted state if we still can derive the old key;
            // otherwise lock (record is still present, lists that were
            // rewritten cleartext remain readable via the filter index
            // and re-encrypt on next unlock+write).
            if let currentCode, let oldKey = try? Self.encryptionKey(code: currentCode, saltEncrypt: existing.saltEncrypt) {
                self.cryptor.activate(key: oldKey)
                _ = self.rewriteAllLocked(snapshots)
            } else {
                self.cryptor.setLocked()
            }
            throw HiddenChatPasscodeError.storeRewriteFailed
        }
        try self.deleteRecordLocked()
        self.lastAuthenticatedAt = 0
        self.unlockedAt = 0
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
            // Clamp the reported date too (deep-04 M9): formatting a
            // far-future/corrupt timestamp in the prompt is not safe.
            return .lockedOut(until: Date(timeIntervalSince1970: min(record.lockoutUntil, now + 86_400)))
        }
        // Never PBKDF2 an oversized code (deep-04 M4): a pasted megabyte
        // string counts as a wrong attempt without deriving.
        let candidate = code.count <= Self.maximumLength ? Self.derive(code: code, salt: record.saltVerify) : nil
        guard let candidate,
              Self.constantTimeEqual(candidate, record.verifier) else {
            // Clamp before incrementing: a corrupt Int.max counter traps.
            record.failedAttempts = min(max(0, record.failedAttempts), Self.maxFailedAttempts) + 1
            if record.failedAttempts >= Self.maxFailedAttempts {
                record.failedAttempts = 0
                record.lockoutUntil = now + Self.lockoutDuration
                try? self.saveRecordLocked(record)
                return .lockedOut(until: Date(timeIntervalSince1970: record.lockoutUntil))
            }
            try? self.saveRecordLocked(record)
            return .wrong(remainingAttempts: max(0, Self.maxFailedAttempts - record.failedAttempts))
        }
        record.failedAttempts = 0
        record.lockoutUntil = 0
        try? self.saveRecordLocked(record)
        guard let key = try? Self.encryptionKey(code: code, saltEncrypt: record.saltEncrypt) else {
            // Derivation failure must not activate an empty key (08-F5).
            self.cryptor.setLocked()
            return .lockedOut(until: Date(timeIntervalSince1970: now + Self.lockoutDuration))
        }
        self.lastAuthenticatedAt = now
        self.unlockedAt = now
        self.cryptor.activate(key: key)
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

    private static func encryptionKey(code: String, saltEncrypt: Data) throws -> Data {
        guard let key = Self.derive(code: code, salt: saltEncrypt), !key.isEmpty else {
            throw HiddenChatPasscodeError.storeRewriteFailed
        }
        return key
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

    // MARK: - Keychain
    //
    // Access group (deep-07 §6): the verifier/salt record lives in the
    // app-group keychain access group `group.<base bundle id>` -- the
    // same team-independent group the stock passcode uses -- whenever
    // the app-group entitlement is granted (tested via the container
    // lookup), so re-signing with a different certificate/team does
    // not orphan it (an orphaned record makes the encrypted hidden
    // list undecryptable and its chats can reappear). Legacy records
    // in the team-default group are migrated on first read/write and
    // deleted only after the grouped copy is live. Without the group
    // entitlement the team-default group is used as a graceful
    // fallback. Derived from the bundle id directly so this file
    // needs no new import/dependency for the keychain lines.
    private var preferredAccessGroup: String? {
        guard let bundleId = Bundle.main.bundleIdentifier else { return nil }
        var baseBundleId = bundleId
        if Bundle.main.bundlePath.hasSuffix(".appex"),
           let lastDot = bundleId.range(of: ".", options: [.backwards]) {
            baseBundleId = String(bundleId[..<lastDot.lowerBound])
        }
        let group = "group.\(baseBundleId)"
        guard FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) != nil else {
            return nil
        }
        return group
    }

    private func baseQuery(accessGroup: String?) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: self.keychainService,
            kSecAttrAccount as String: self.keychainAccount,
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }

    /// Copies of the record outside `preferred` (legacy team-default
    /// group), as (accessGroup, data) pairs. A query without an access
    /// group searches every group this process may access.
    private func legacyCopies(excluding preferred: String) -> [(accessGroup: String, data: Data?)] {
        var query = self.baseQuery(accessGroup: nil)
        query[kSecReturnAttributes as String] = true
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let items = result as? [[String: Any]] else {
            return []
        }
        return items.compactMap { item in
            guard let group = item[kSecAttrAccessGroup as String] as? String,
                  group != preferred else {
                return nil
            }
            return (accessGroup: group, data: item[kSecValueData as String] as? Data)
        }
    }

    private func loadRecord() -> Record? {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.loadRecordLocked()
    }

    private func loadRecordLocked() -> Record? {
        let preferred = self.preferredAccessGroup
        var query = self.baseQuery(accessGroup: preferred)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        var data: Data?
        if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess {
            data = item as? Data
        }
        if data == nil, let preferred {
            // Migration read: look for a legacy team-default record,
            // copy it into the app-group group, delete the legacy copy
            // only after the grouped write succeeds. The record is
            // returned even if migration fails; next access retries.
            for legacy in self.legacyCopies(excluding: preferred) {
                guard let legacyData = legacy.data else { continue }
                if (try? self.writeRecordDataLocked(legacyData, accessGroup: preferred)) != nil {
                    _ = SecItemDelete(self.baseQuery(accessGroup: legacy.accessGroup) as CFDictionary)
                }
                data = legacyData
                break
            }
        }
        guard let data,
              var record = try? JSONDecoder().decode(Record.self, from: data) else {
            return nil
        }
        // Sanitize numeric fields from storage (deep-04 M9) so no caller
        // can trap on them; the credential material is untouched.
        record.failedAttempts = min(max(0, record.failedAttempts), Self.maxFailedAttempts)
        if !record.lockoutUntil.isFinite {
            record.lockoutUntil = Date().timeIntervalSince1970 + Self.lockoutDuration
        }
        return record
    }

    private func writeRecordDataLocked(_ data: Data, accessGroup: String?) throws {
        let query = self.baseQuery(accessGroup: accessGroup)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(addQuery as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw HiddenChatPasscodeError.keychainError(status)
        }
    }

    private func saveRecordLocked(_ record: Record) throws {
        guard let data = try? JSONEncoder().encode(record) else {
            throw HiddenChatPasscodeError.keychainError(errSecInternalError)
        }
        let preferred = self.preferredAccessGroup
        do {
            try self.writeRecordDataLocked(data, accessGroup: preferred)
        } catch {
            // Graceful fallback: container reachable but keychain group
            // not honoured -- keep the record usable in the
            // team-default group instead of failing the save.
            guard preferred != nil else { throw error }
            NSLog("[SG.HiddenChats] WARNING: app-group keychain write failed; falling back to team-default group")
            try self.writeRecordDataLocked(data, accessGroup: nil)
            return
        }
        // Grouped copy is live; remove legacy copies so a stale
        // team-default record can never resurrect.
        if let preferred {
            for legacy in self.legacyCopies(excluding: preferred) {
                _ = SecItemDelete(self.baseQuery(accessGroup: legacy.accessGroup) as CFDictionary)
            }
        }
    }

    private func deleteRecordLocked() throws {
        // Delete every copy (grouped + legacy) so removal cannot leave
        // a team-default record behind to resurrect after a re-sign.
        let preferred = self.preferredAccessGroup
        var groups: [String] = []
        if let preferred {
            groups.append(preferred)
            groups.append(contentsOf: self.legacyCopies(excluding: preferred).map { $0.accessGroup })
        }
        if groups.isEmpty {
            let status = SecItemDelete(self.baseQuery(accessGroup: nil) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw HiddenChatPasscodeError.keychainError(status)
            }
            return
        }
        var firstFailure: OSStatus?
        for group in groups {
            let status = SecItemDelete(self.baseQuery(accessGroup: group) as CFDictionary)
            if status != errSecSuccess && status != errSecItemNotFound && firstFailure == nil {
                firstFailure = status
            }
        }
        if let firstFailure {
            throw HiddenChatPasscodeError.keychainError(firstFailure)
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

/// Paste/typing guard shared by both passcode fields (deep-04 M4):
/// ASCII digits only, never longer than `maximumLength`. Rejecting here
/// means a huge clipboard paste never reaches the dots label or PBKDF2.
private func sgPasscodeField(_ textField: UITextField,
                             shouldChangeCharactersIn range: NSRange,
                             replacementString string: String) -> Bool {
    guard string.allSatisfy({ $0.isNumber && $0.isASCII }) else {
        return false
    }
    let currentCount = textField.text?.count ?? 0
    return currentCount - range.length + string.count <= HiddenChatPasscodeManager.maximumLength
}

/// Truncation belt-and-braces for any path that sets the field text
/// without going through the delegate (deep-04 M4). Returns the capped
/// digit count for the dots label.
private func sgCapPasscodeField(_ textField: UITextField) -> Int {
    let text = textField.text ?? ""
    let capped = String(text.filter({ $0.isNumber && $0.isASCII }).prefix(HiddenChatPasscodeManager.maximumLength))
    if capped != text {
        textField.text = capped
    }
    return capped.count
}

/// One-shot passcode prompt. Presents the numeric keypad on appear.
public final class HiddenChatPasscodePromptViewController: UIViewController, UITextFieldDelegate {

    private let manager: HiddenChatPasscodeManager
    private let completion: (HiddenChatPasscodePromptResult) -> Void
    /// PBKDF2 runs off-main (deep-04 M3); these latch re-entry and make
    /// the completion fire exactly once.
    private var isWorking = false
    private var didFinish = false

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
        // No swipe-to-dismiss: the completion contract (and the off-main
        // verify/commit) requires an explicit Unlock/Cancel outcome.
        self.isModalInPresentation = true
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
        self.codeField.delegate = self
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

    public func textField(_ textField: UITextField, shouldChangeCharactersIn range: NSRange, replacementString string: String) -> Bool {
        return sgPasscodeField(textField, shouldChangeCharactersIn: range, replacementString: string)
    }

    @objc private func codeChanged() {
        let count = sgCapPasscodeField(self.codeField)
        self.dotsLabel.text = String(repeating: "●", count: count)
        if count >= HiddenChatPasscodeManager.maximumLength {
            self.unlockPressed()
        }
    }

    private func setWorking(_ working: Bool) {
        self.isWorking = working
        self.unlockButton.isEnabled = !working
        self.cancelButton.isEnabled = !working
        self.codeField.isEnabled = !working
    }

    @objc private func unlockPressed() {
        guard !self.isWorking, !self.didFinish else {
            return
        }
        let code = self.codeField.text ?? ""
        let manager = self.manager
        self.setWorking(true)
        // 100k-iteration PBKDF2 (x2 on success) off the main thread
        // (deep-04 M3); the manager is lock-guarded and thread-safe.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = manager.verify(code)
            DispatchQueue.main.async {
                guard let self, !self.didFinish else {
                    return
                }
                switch result {
                case .success:
                    self.didFinish = true
                    let completion = self.completion
                    self.dismiss(animated: true) { completion(.authenticated) }
                case let .wrong(remaining):
                    self.setWorking(false)
                    self.errorLabel.text = "Wrong passcode — \(remaining) attempt\(remaining == 1 ? "" : "s") left."
                    self.codeField.text = ""
                    self.dotsLabel.text = ""
                    self.codeField.becomeFirstResponder()
                case let .lockedOut(until):
                    self.setWorking(false)
                    self.errorLabel.text = "Too many wrong attempts. Try again at \(Self.timeFormatter.string(from: until))."
                    self.codeField.text = ""
                    self.dotsLabel.text = ""
                    self.codeField.resignFirstResponder()
                    self.updateLockoutLabel()
                case .noPasscodeSet:
                    self.setWorking(false)
                    self.errorLabel.text = "No passcode is set."
                }
            }
        }
    }

    @objc private func cancelPressed() {
        guard !self.isWorking, !self.didFinish else {
            return
        }
        self.didFinish = true
        let completion = self.completion
        self.dismiss(animated: true) { completion(.cancelled) }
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
public final class HiddenChatPasscodeSetupViewController: UIViewController, UITextFieldDelegate {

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
    private let store: HiddenChatStore
    private let completion: (SetupResult) -> Void

    private var phase: Phase = .enterNew
    private var currentCode: String?
    private var newCode: String?
    /// PBKDF2 runs off-main (deep-04 M3); latch re-entry / double-finish.
    private var isWorking = false
    private var didFinish = false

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
                store: HiddenChatStore,
                completion: @escaping (SetupResult) -> Void) {
        self.manager = manager
        self.mode = mode
        self.store = store
        self.completion = completion
        super.init(nibName: nil, bundle: nil)
        self.modalPresentationStyle = .formSheet
        // No swipe-to-dismiss: the completion contract (and the off-main
        // verify/commit) requires an explicit Unlock/Cancel outcome.
        self.isModalInPresentation = true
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
        self.codeField.delegate = self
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

    public func textField(_ textField: UITextField, shouldChangeCharactersIn range: NSRange, replacementString string: String) -> Bool {
        return sgPasscodeField(textField, shouldChangeCharactersIn: range, replacementString: string)
    }

    @objc private func codeChanged() {
        let count = sgCapPasscodeField(self.codeField)
        self.dotsLabel.text = String(repeating: "●", count: count)
    }

    private func setWorking(_ working: Bool) {
        self.isWorking = working
        self.nextButton.isEnabled = !working
        self.cancelButton.isEnabled = !working
        self.codeField.isEnabled = !working
    }

    @objc private func nextPressed() {
        guard !self.isWorking, !self.didFinish else {
            return
        }
        let code = self.codeField.text ?? ""
        switch self.phase {
        case .enterNew:
            if self.mode == .change, self.currentCode == nil {
                // Step 1 of change: verify the current code off-main
                // (deep-04 M3 — 100k-iteration PBKDF2).
                let manager = self.manager
                self.setWorking(true)
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    let result = manager.verify(code)
                    DispatchQueue.main.async {
                        guard let self, !self.didFinish else {
                            return
                        }
                        self.setWorking(false)
                        switch result {
                        case .success:
                            self.currentCode = code
                            self.clearEntry()
                            self.errorLabel.text = ""
                            self.updatePhaseUI()
                            self.codeField.becomeFirstResponder()
                        case let .wrong(remaining):
                            self.errorLabel.text = "Wrong passcode — \(remaining) attempt\(remaining == 1 ? "" : "s") left."
                            self.clearEntry()
                            self.codeField.becomeFirstResponder()
                        case let .lockedOut(until):
                            self.errorLabel.text = "Too many wrong attempts. Try again at \(until)."
                            self.clearEntry()
                        case .noPasscodeSet:
                            self.errorLabel.text = "No passcode is set."
                        }
                    }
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
            // Commit off-main (deep-04 M3): up to three PBKDF2 derivations
            // plus the all-accounts store rewrite. Values are captured;
            // held codes on self are cleared only on the outcome paths
            // that cleared them before.
            let manager = self.manager
            let mode = self.mode
            let store = self.store
            let currentCode = self.currentCode
            self.setWorking(true)
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                var failure: Error?
                do {
                    if mode == .setup {
                        try manager.setPasscode(newCode, store: store)
                    } else if let currentCode {
                        try manager.changePasscode(oldCode: currentCode, newCode: newCode, store: store)
                    } else {
                        throw HiddenChatPasscodeError.noPasscodeSet
                    }
                } catch {
                    failure = error
                }
                DispatchQueue.main.async {
                    guard let self, !self.didFinish else {
                        return
                    }
                    guard let failure else {
                        self.didFinish = true
                        self.clearHeldCodes()
                        let completion = self.completion
                        self.dismiss(animated: true) { completion(.done) }
                        return
                    }
                    self.setWorking(false)
                    if let passcodeError = failure as? HiddenChatPasscodeError, passcodeError == .storeRewriteFailed {
                        self.errorLabel.text = "Could not rewrite the hidden list. Your old passcode is unchanged."
                        self.clearHeldCodes()
                        self.phase = .enterNew
                        self.clearEntry()
                        self.updatePhaseUI()
                    } else if let passcodeError = failure as? HiddenChatPasscodeError, passcodeError == .wrongCurrentPasscode {
                        self.errorLabel.text = "The current passcode changed. Start again."
                        self.clearHeldCodes()
                        self.phase = .enterNew
                        self.clearEntry()
                        self.updatePhaseUI()
                    } else {
                        self.errorLabel.text = "Could not save the passcode. Try again."
                    }
                    self.codeField.becomeFirstResponder()
                }
            }
        }
    }

    @objc private func cancelPressed() {
        guard !self.isWorking, !self.didFinish else {
            return
        }
        self.didFinish = true
        self.clearHeldCodes()
        // Cancelling change after step-1 verify must not leave the
        // session unlocked if it was locked on entry (08-F3): re-lock
        // unconditionally on cancel; reveal re-prompts anyway.
        if self.mode == .change {
            self.manager.lockSession()
        }
        let completion = self.completion
        self.dismiss(animated: true) { completion(.cancelled) }
    }
}
