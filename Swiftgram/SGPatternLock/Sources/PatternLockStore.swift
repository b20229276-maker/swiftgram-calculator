import Foundation
import CryptoKit
import Security
import Darwin

/// What a pattern unlocks. The pattern lock is a *separate* credential from
/// the stock PIN: one hash record is stored per scope, so the app-lock
/// pattern and the hidden-chats pattern (Worker 9's feature, H1) are
/// independent — losing/changing one never affects the other. Worker 9's
/// hidden-chats gate reuses this module with `.hiddenChats`; see
/// `analysis/patches/w11-hidden-chats.patch.txt`.
public enum PatternLockScope: String, Sendable {
    /// The app lock (H8): an alternative to the stock passcode.
    case appLock = "appLock"
    /// The hidden-chats gate (H1): an alternative to the hidden-chats PIN.
    /// BLOCKER (R4, 2026-12-07 — see `analysis/patches/w11-hidden-chats.patch.txt`):
    /// this scope on its own CANNOT unlock Worker 9's hidden list. The
    /// list is AES-GCM encrypted under a PBKDF2(passcode, saltEncrypt)
    /// key that is derived in memory at PIN-verify time and never stored
    /// (`HiddenChatPasscodeManager` / `HiddenChatPasscodeCryptor`), so a
    /// pattern hash — a different, independent credential — cannot
    /// produce that key, and a pattern success does not touch the
    /// manager's session. Until the coordinator picks a design (pattern
    /// wraps the list key, or pattern gates visibility while the PIN
    /// still decrypts, or the scope is dropped), Worker 9 must NOT
    /// present this scope as a working hidden-chats unlock. The record
    /// itself is still a valid separate pattern credential; it is the
    /// *wiring to Worker 9's encrypted store* that is missing, not the
    /// storage.
    case hiddenChats = "hiddenChats"
}

/// Errors from pattern storage / verification. Deliberately separate from
/// `PasscodeError` (PasscodeCore): the pattern store is self-contained so
/// this module needs no dependency on `PasscodeCore`, and so a pattern
/// failure can never be confused with a PIN failure in either log.
public enum PatternLockError: Error, Equatable {
    /// No pattern is enrolled for this scope.
    case notEnrolled
    /// The drawn pattern did not match the stored hash.
    case mismatch
    /// Input is refused until the cooldown expires; `remaining` is seconds.
    case cooldown(Int)
    /// The pattern is unusable (too short, repeated dots, bad indices).
    case invalidPattern
    /// The stored record is corrupt or the Keychain call failed.
    case storageFailure
    /// The device RNG failed (practically unreachable; surfaced, not hidden).
    case unavailable
}

/// A pattern is a sequence of dot indices on the 3x3 grid, row-major:
///
///     0 1 2
///     3 4 5
///     6 7 8
///
/// Rules (enforced by `PatternView` and re-checked here, so a caller can
/// never store a pattern the view could not have produced):
/// - 4...9 dots (minimum 4 is the Android lock-pattern convention; the
///   TurboTel smali does not state its own minimum — verify on Mac, see
///   `SGPatternLock/CLAUDE.md`).
/// - No dot may appear twice.
public enum PatternLockPattern {
    public static let minimumLength = 4
    public static let maximumLength = 9

    public static func isValid(_ pattern: [Int]) -> Bool {
        guard (minimumLength...maximumLength).contains(pattern.count) else { return false }
        guard pattern.allSatisfy({ (0..<9).contains($0) }) else { return false }
        return Set(pattern).count == pattern.count
    }

    /// Canonical encoding: one byte per dot. This — never the dot indices
    /// as text, never a joined string — is what gets hashed.
    static func canonicalData(_ pattern: [Int]) -> Data {
        return Data(pattern.map { UInt8($0) })
    }
}

/// Storage + verification for one pattern scope.
///
/// Security model (mirrors the stock passcode lock where possible):
/// - **Only a hash is ever stored.** The raw dot sequence exists only in
///   memory while the user is drawing, and is dropped by the caller after
///   use (`PatternLockViewController` clears its pending pattern on every
///   transition). It is dropped, not explicitly zeroed in memory — the
///   old array buffer is released, not overwritten — so do not claim
///   zeroing. (R4 fix: the earlier doc said "zeroed".) What is persisted
///   is a salted, iterated SHA-256 digest.
/// - Hashing is iterated SHA-256 over `salt || pattern`, 100,000 rounds
///   (CryptoKit only — no CommonCrypto dependency). This is *not* PBKDF2:
///   the stock lock's `PasscodeCrypto.derive` (PBKDF2-HMAC-SHA256, 600k+
///   iterations, device-secret-bound) is stronger, and a Mac-side reviewer
///   may swap `hash(pattern:salt:)` for it by adding a `PasscodeCore`
///   dependency; the record format is versioned (`version = 1`) so a
///   stronger KDF can be introduced as version 2 with migration.
/// - Records live in the Keychain (service `org.telegram.patternlock.v1`,
///   `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`, not synchronizable,
///   in the app-group access group `group.<base bundle id>` when that
///   entitlement is granted (deep-07 §6): the group string is
///   team-independent, so re-signing with a different certificate does
///   not orphan the record. Legacy records in the team-default group
///   are migrated on first read/write. Without the group entitlement
///   the team-default group is used (graceful fallback; record is then
///   team-bound until a grouped signing migrates it).
/// - Failed attempts mirror the stock lock (`PasscodeCredentialStore`):
///   6 failures → 60-second cooldown, attempt state persisted in the
///   Keychain, cleared on success, boot-aware (a reboot keeps the
///   cooldown, exactly like the stock `Attempts` record).
public final class PatternLockStore: @unchecked Sendable {
    private struct Record: Codable {
        var version: Int = 1
        var salt: Data
        var iterations: Int
        var digest: Data
    }

    private struct AttemptsRecord: Codable {
        var count: Int = 0
        var boot: Int64 = 0
        /// Uptime (seconds since boot) at which input is allowed again; 0
        /// means "no cooldown".
        var deadlineUptime: TimeInterval = 0
    }

    /// Stock parity: `PasscodeCredentialStore` cools down at 6 failures.
    public static let maxFailuresBeforeCooldown = 6
    /// Stock parity: `PasscodeCredentialStore` cools down for 60 seconds.
    public static let cooldownSeconds: TimeInterval = 60

    private static let service = "org.telegram.patternlock.v1"
    private static let hashIterations = 100_000

    private let scope: PatternLockScope
    private let clock: () -> (boot: Int64, uptime: TimeInterval)

    public init(
        scope: PatternLockScope,
        clock: @escaping () -> (Int64, TimeInterval) = {
            var time = timeval()
            var size = MemoryLayout<timeval>.size
            guard sysctlbyname("kern.boottime", &time, &size, nil, 0) == 0 else {
                return (0, ProcessInfo.processInfo.systemUptime)
            }
            return (Int64(time.tv_sec), ProcessInfo.processInfo.systemUptime)
        }
    ) {
        self.scope = scope
        self.clock = clock
    }

    private var recordAccount: String { "pattern.\(self.scope.rawValue)" }
    private var attemptsAccount: String { "pattern.\(self.scope.rawValue).attempts" }

    // MARK: - Enrollment

    public func isEnrolled() -> Bool {
        // Fail-safe for the app-lock presentation decision: a corrupt or
        // unreadable record reads as "not enrolled" so the PIN screen is
        // offered instead of a pattern that can never verify. Settings
        // must use `enrollmentState()` so a corrupt record is shown as
        // enrolled-and-removable, not as first-time setup (audit M3).
        return (try? self.readRecord()) != nil
    }

    public enum EnrollmentState: Equatable {
        case enrolled
        case notEnrolled
        /// A record exists (or the Keychain read failed) but it cannot be
        /// used: corrupt shape, out-of-range iteration count, or a
        /// Keychain error. PIN-authenticated reset/remove must still be
        /// offered for this state (audit C2/C3/H4).
        case unavailable
    }

    public func enrollmentState() -> EnrollmentState {
        do {
            return try self.readRecord() != nil ? .enrolled : .notEnrolled
        } catch {
            return .unavailable
        }
    }

    /// Stores a new pattern, replacing any previous one for this scope, and
    /// clears the failure counter. Callers must have authenticated the user
    /// first (current pattern, or the stock PIN) — this store does not
    /// authenticate; it only persists.
    public func setPattern(_ pattern: [Int]) throws {
        guard PatternLockPattern.isValid(pattern) else { throw PatternLockError.invalidPattern }
        let salt = try Self.randomBytes(count: 16)
        let digest = Self.hash(pattern: PatternLockPattern.canonicalData(pattern), salt: salt, iterations: Self.hashIterations)
        let record = Record(salt: salt, iterations: Self.hashIterations, digest: digest)
        try self.write(data: JSONEncoder().encode(record), account: self.recordAccount)
        // Best-effort (audit M2): the new pattern is already live, so a
        // failure to clear the attempts record must not report enrollment
        // as failed (the user would believe the old pattern still works).
        // A stale attempts record only imposes at most one cooldown.
        try? self.remove(account: self.attemptsAccount)
    }

    /// Removes the enrolled pattern for this scope and clears its failure
    /// counter. Callers must have authenticated the user first (same rule
    /// as `setPattern`).
    public func removePattern() throws {
        // Deletes by account, independent of record contents, so a
        // corrupt/unusable record is always removable through the
        // PIN-authenticated settings path (audit C2/C3).
        try self.remove(account: self.recordAccount)
        // Best-effort (audit M2): the credential is already gone.
        try? self.remove(account: self.attemptsAccount)
    }

    // MARK: - Verification (with stock-matching failure handling)

    /// Seconds remaining in the cooldown, 0 when input is allowed.
    public func cooldownRemaining() throws -> Int {
        let attempts = try self.loadAttempts()
        let now = self.clock()
        guard attempts.count >= Self.maxFailuresBeforeCooldown else { return 0 }
        // Boot-aware, like the stock store: a reboot during a cooldown
        // keeps the user waiting the full 60 s from the new boot.
        if attempts.boot != now.boot {
            return Int(Self.cooldownSeconds)
        }
        return Int(max(0, min(Self.cooldownSeconds, ceil(attempts.deadlineUptime - now.uptime))))
    }

    /// Verifies a drawn pattern against the stored hash. Returns `true` on
    /// match (and clears the failure counter); throws `.mismatch` on a
    /// wrong pattern (recording the failure, starting the cooldown at the
    /// threshold), `.cooldown` while input is refused, `.notEnrolled` when
    /// no pattern exists for this scope.
    @discardableResult
    public func verify(_ pattern: [Int]) throws -> Bool {
        guard PatternLockPattern.isValid(pattern) else { throw PatternLockError.invalidPattern }
        guard let record = try self.readRecord() else { throw PatternLockError.notEnrolled }
        let remaining = try self.cooldownRemaining()
        guard remaining == 0 else { throw PatternLockError.cooldown(remaining) }

        let digest = Self.hash(pattern: PatternLockPattern.canonicalData(pattern), salt: record.salt, iterations: record.iterations)
        if Self.constantTimeEqual(digest, record.digest) {
            // Best-effort (audit M2): a correct pattern must not be
            // reported as wrong because clearing attempts failed.
            try? self.remove(account: self.attemptsAccount)
            return true
        } else {
            // A bookkeeping failure must not mask the mismatch (audit
            // M2); the view controller imposes an in-memory cooldown so
            // repeated write failures cannot grant unlimited guesses.
            try? self.recordFailure()
            throw PatternLockError.mismatch
        }
    }

    /// Current failure count (for UI/debug only; never shown to the user as
    /// a countdown of remaining guesses).
    public func failureCount() throws -> Int {
        return try self.loadAttempts().count
    }

    // MARK: - Hashing

    static func hash(pattern: Data, salt: Data, iterations: Int) -> Data {
        var digest = Data(SHA256.hash(data: salt + pattern))
        // Iterate: each round mixes the previous digest with the pattern.
        // The pattern bytes are in every round so a precomputed table for
        // one salt cannot be reused across patterns.
        for _ in 1..<max(1, iterations) {
            digest = Data(SHA256.hash(data: digest + pattern))
        }
        return digest
    }

    private static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var difference: UInt8 = 0
        for index in lhs.indices {
            difference |= lhs[index] ^ rhs[index]
        }
        return difference == 0
    }

    private static func randomBytes(count: Int) throws -> Data {
        var bytes = Data(count: count)
        let status = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }
        guard status == errSecSuccess else { throw PatternLockError.unavailable }
        return bytes
    }

    // MARK: - Attempts bookkeeping (stock parity)

    private func loadAttempts() throws -> AttemptsRecord {
        guard let data = try self.read(account: self.attemptsAccount) else {
            return AttemptsRecord(boot: self.clock().boot)
        }
        let now = self.clock()
        guard var value = try? JSONDecoder().decode(AttemptsRecord.self, from: data),
              (0...1_000_000).contains(value.count),
              value.deadlineUptime.isFinite, value.deadlineUptime >= 0 else {
            // Self-healing (audit C3): a corrupt attempts record must not
            // make the pattern permanently unusable/unremovable. Replace
            // it with a record at the cooldown threshold imposing one
            // full cooldown, then normal operation resumes. An attacker
            // who corrupts the record gains nothing (they get a cooldown,
            // not a reset counter). The healed value is returned even if
            // the rewrite fails, so verification is never blocked forever
            // by this record; PIN-authenticated removal also remains.
            let healed = AttemptsRecord(
                count: Self.maxFailuresBeforeCooldown,
                boot: now.boot,
                deadlineUptime: now.uptime + Self.cooldownSeconds
            )
            if let encoded = try? JSONEncoder().encode(healed) {
                try? self.write(data: encoded, account: self.attemptsAccount)
            }
            return healed
        }
        if value.boot != now.boot {
            // New boot: same rule as the stock store — the cooldown restarts
            // at the full 60 s when the threshold had been reached.
            value.boot = now.boot
            value.deadlineUptime = value.count >= Self.maxFailuresBeforeCooldown ? now.uptime + Self.cooldownSeconds : 0
            try? self.write(data: JSONEncoder().encode(value), account: self.attemptsAccount)
        } else if value.deadlineUptime > now.uptime + Self.cooldownSeconds {
            // A deadline further out than one cooldown (corruption or
            // tampering) would otherwise clamp the reported remaining
            // time at 60 s effectively forever. Clamp it to one cooldown.
            value.deadlineUptime = now.uptime + Self.cooldownSeconds
            try? self.write(data: JSONEncoder().encode(value), account: self.attemptsAccount)
        }
        return value
    }

    private func recordFailure() throws {
        var attempts = try self.loadAttempts()
        attempts.count = min(1_000_000, attempts.count + 1)
        if attempts.count >= Self.maxFailuresBeforeCooldown {
            attempts.deadlineUptime = self.clock().uptime + Self.cooldownSeconds
        }
        try self.write(data: JSONEncoder().encode(attempts), account: self.attemptsAccount)
    }

    // MARK: - Keychain (self-contained; no PasscodeCore dependency)

    private func readRecord() throws -> Record? {
        guard let data = try self.read(account: self.recordAccount) else { return nil }
        guard let record = try? JSONDecoder().decode(Record.self, from: data),
              record.version == 1,
              record.salt.count == 16,
              // Bounded (audit H4): an unbounded stored count (corruption
              // or a planted item) would hang verification effectively
              // forever. Out-of-range is storageFailure, recoverable via
              // the PIN-authenticated reset/remove path.
              (1...1_000_000).contains(record.iterations),
              record.digest.count == 32 else {
            throw PatternLockError.storageFailure
        }
        return record
    }

    // MARK: - Keychain access group (deep-07 §6)
    //
    // The preferred group is `group.<base bundle id>` -- the same
    // team-independent group the stock passcode uses -- so a re-sign
    // with a different certificate/team does not orphan the pattern
    // record or the attempts record. It is only usable when the
    // app-group entitlement is actually granted, which the container
    // lookup tests. SGPatternLock deliberately has no dependencies, so
    // the group id is derived from the bundle id here (stripping an
    // appex suffix) instead of importing SGAppGroupIdentifier.
    private static var preferredAccessGroup: String? {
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

    private func baseQuery(account: String, accessGroup: String?) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }

    /// All copies of `account` outside `preferred` (legacy team-default
    /// group records), as (accessGroup, data) pairs. A query without an
    /// access group searches every group this process may access.
    private func legacyCopies(account: String, excluding preferred: String) -> [(accessGroup: String, data: Data?)] {
        var query = self.baseQuery(account: account, accessGroup: nil)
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

    private func deleteCopies(account: String, accessGroups: [String]) {
        for group in accessGroups {
            _ = SecItemDelete(self.baseQuery(account: account, accessGroup: group) as CFDictionary)
        }
    }

    private func read(account: String) throws -> Data? {
        let preferred = Self.preferredAccessGroup
        var query = self.baseQuery(account: account, accessGroup: preferred)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data {
            return data
        }
        if status != errSecItemNotFound && preferred == nil {
            throw PatternLockError.storageFailure
        }
        // Migration read (deep-07 §6): nothing in the app-group group
        // yet -- look for a legacy team-default-group record, copy it
        // into the group, and only then delete the legacy copy. The
        // data is returned even if migration fails, so verification is
        // never blocked by it; the next read/write retries.
        guard let preferred else { return nil }
        for legacy in self.legacyCopies(account: account, excluding: preferred) {
            guard let data = legacy.data else { continue }
            if (try? self.write(data: data, account: account)) != nil {
                self.deleteCopies(account: account, accessGroups: [legacy.accessGroup])
            }
            return data
        }
        if status != errSecItemNotFound {
            throw PatternLockError.storageFailure
        }
        return nil
    }

    private func write(data: Data, account: String) throws {
        let preferred = Self.preferredAccessGroup
        do {
            try self.write(data: data, account: account, accessGroup: preferred)
        } catch {
            // Graceful fallback: group container reachable but the
            // keychain group not honoured (errSecMissingEntitlement
            // class) -- keep the record usable in the team-default
            // group rather than failing enrollment/attempts outright.
            guard preferred != nil else { throw error }
            NSLog("[SG.PatternLock] WARNING: app-group keychain write failed; falling back to team-default group")
            try self.write(data: data, account: account, accessGroup: nil)
            return
        }
        // The grouped copy is live; remove any legacy copies so a stale
        // team-default record can never resurrect (e.g. attempts reset).
        if let preferred {
            self.deleteCopies(account: account,
                              accessGroups: self.legacyCopies(account: account, excluding: preferred).map { $0.accessGroup })
        }
    }

    private func write(data: Data, account: String, accessGroup: String?) throws {
        let query = self.baseQuery(account: account, accessGroup: accessGroup)
        // Assert accessibility on every write (audit M4): updating only
        // the value would preserve weaker attributes of a pre-existing
        // (planted/restored/migrated) item forever. No
        // kSecAttrAccessControl is set by design: this is a verifier
        // hash, and binding it to user presence would break the
        // pattern-first unlock it exists to serve; offline-guessing
        // resistance rests on the salted iterated hash (audit M1).
        let update: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw PatternLockError.storageFailure }
        var insert = query
        insert[kSecValueData as String] = data
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let addStatus = SecItemAdd(insert as CFDictionary, nil)
        guard addStatus == errSecSuccess else { throw PatternLockError.storageFailure }
    }

    private func remove(account: String) throws {
        // Delete every copy (grouped + legacy) so removal cannot leave
        // a team-default record behind to resurrect after a re-sign.
        let preferred = Self.preferredAccessGroup
        var groups: [String] = []
        if let preferred {
            groups.append(preferred)
            groups.append(contentsOf: self.legacyCopies(account: account, excluding: preferred).map { $0.accessGroup })
        }
        if groups.isEmpty {
            let status = SecItemDelete(self.baseQuery(account: account, accessGroup: nil) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw PatternLockError.storageFailure
            }
            return
        }
        var firstFailure: OSStatus?
        for group in groups {
            let status = SecItemDelete(self.baseQuery(account: account, accessGroup: group) as CFDictionary)
            if status != errSecSuccess && status != errSecItemNotFound && firstFailure == nil {
                firstFailure = status
            }
        }
        guard firstFailure == nil else { throw PatternLockError.storageFailure }
    }
}
