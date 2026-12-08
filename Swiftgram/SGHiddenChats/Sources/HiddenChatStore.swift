import Foundation
import SGAppGroupIdentifier

/// Per-account local store of hidden dialog (peer) IDs.
///
/// Spec: `APK_FEATURE_INVENTORY.md` §3.2 H1 — Android TurboTel "Hidden Chats":
/// chats removed from the main list, inaccessible without a password. This file
/// owns only the *data layer* (which peer IDs are hidden, for which account);
/// the passcode gate and the hidden-chats screen itself belong to Worker 9,
/// and the view-layer filtering belongs to `HiddenChatFilter`.
///
/// ## Identity of a hidden dialog
///
/// A hidden dialog is identified by the raw `Int64` value of its `PeerId`
/// (`PeerId.toInt64()` at the call site). The store deliberately does **not**
/// use `EnginePeer.Id` / `import TelegramEngine`: this module must stay
/// linkable from the app, the Notification Service extension and the Share
/// extension, and a TelegramEngine dependency would drag the whole engine
/// into those extensions. The Postbox → TelegramEngine refactor rules
/// (root `CLAUDE.md`) were checked: no new engine wrapper is needed here
/// because the store never touches a Postbox type — it stores plain `Int64`s.
/// Call sites convert with `peerId.toInt64()` (Postbox `Peer.swift:195`) and
/// back with `PeerId(_:)` / `PeerId(namespace:id:)` as applicable.
///
/// ## Persistence (follows `SGSimpleSettings`)
///
/// Values live in the **app-group** `UserDefaults` (`sgAppGroupIdentifier()`),
/// exactly like `SGSimpleSettings`'s group defaults (`hideAccountInNotifications`,
/// `pinnedMessageNotifications`, …). The app group is required so the
/// Notification Service extension and the Share extension can read the same
/// hidden set without the app running. One key per account:
/// `sgHiddenChats.<accountId>` → JSON-encoded `[Int64]` (stored as `Data`;
/// a legacy plain `[Int64]` array under the same key is still read).
///
/// The store is **not** in Postbox: the hidden set is a local UI preference,
/// not synced server state, and it must be readable by extensions that must
/// never open the account database (see `submodules/Postbox/CLAUDE.md` — only
/// the owner deletes/recovers the DB; extensions are non-owners).
///
/// ## H4 — the passcode-loss warning, and an honest statement about it
///
/// Android's warning (ARSC `0x7f10094b`), reproduced verbatim as
/// `HiddenChatStore.passcodeLossWarning`:
/// "Note: if you forget the passcode, you'll need to delete and reinstall the
/// app. All hidden chats will be lost"
///
/// Whether this store meets that claim depends on what "lost" is taken to mean:
///
/// * **Literal reinstall claim — MET.** The app-group container (including
///   its `UserDefaults`) is deleted with the app, so deleting and reinstalling
///   genuinely wipes the hidden set. An unhidden-via-reinstall chat simply
///   reappears in the main list; no message data is ever deleted by hiding
///   (hiding is view-layer only — see `HiddenChatFilter`).
/// * **Cryptographic claim ("unrecoverable without the passcode") — NOT MET
///   by the default configuration.** With the default identity cryptor the
///   IDs are stored in cleartext in the app-group container. The passcode
///   gates *UI access* to the hidden list; it does not encrypt the list. The
///   IDs could be recovered from an unencrypted device backup or from a read
///   of the app container without knowing the passcode. Android's claim is
///   only as strong as its own storage, and this port does not over-claim.
///
/// To fully meet the cryptographic reading, plug a passcode-derived cryptor
/// (see `HiddenChatStoreCryptor`): derive the key from the passcode with a
/// KDF, never store the key, keep only the salt alongside the blob. Then
/// forgetting the passcode genuinely makes the list undecryptable — and
/// reinstall still wipes it too. That cryptor is Worker 9's to supply when the
/// passcode screen lands; the store accepts it without any change here.
///
/// ## Locked-cryptor write rule (R3 fix, 2026-12-07)
///
/// A write is **refused** when the cryptor cannot encrypt (it returns
/// `nil`, e.g. Worker 9's passcode cryptor while `.locked`): `add` /
/// `remove` / `setHidden` / `replaceAll` return `false`, nothing is
/// persisted, and no `didChangeNotification` is posted. The previous
/// behaviour — falling back to storing the blob cleartext
/// (`cryptor.encrypt(encoded) ?? encoded`) — silently downgraded an
/// encrypted store the first time anyone wrote while locked, which is
/// exactly the state the passcode is meant to protect. Callers that need
/// to write while locked must authenticate first (Worker 9's
/// `HiddenChatHideActions.performHide` prompts for the passcode); the
/// store itself never writes cleartext on behalf of a locked cryptor.
/// The same rule applies on read: `decrypt` returning `nil` reads as "no
/// hidden chats" — the raw blob is never decoded as a fallback, since it
/// may be ciphertext, or cleartext written before the cryptor was set.
///
/// ## Thread safety
///
/// All public methods are safe to call from any thread (single serial queue).
/// Changes post `HiddenChatStore.didChangeNotification` on the main queue so
/// the chat list can reload; observers must re-read through the filter,
/// never cache a stale snapshot across a change.
/// ## Filter index (audit 07-F2 / 08-F1 fix, 2026-12-08)
///
/// Filtering must work while the passcode session is LOCKED and inside
/// extensions that never hold the passcode key, so the encrypted reveal
/// list cannot be the filter source (identity/locked reads returned []
/// and hidden chats reappeared). The store therefore maintains a second,
/// filter-readable index `sgHiddenChatFilter.<accountId>` (JSON `[Int64]`)
/// written in the same `writeLocked` as the reveal blob. Every filter
/// site uses `HiddenChatStore.filterPeerIdSet(accountId:)` /
/// `hiddenPeerIdSet()` (now defined as the filter set); only the
/// passcode-gated reveal screen uses `hiddenPeerIds()` (cryptor-gated).
/// Honest scope: peer IDs in the filter index are readable from an
/// extracted app-group container (Android parity); the passcode still
/// gates every in-app reveal/open path, and the reveal blob stays
/// AES-GCM encrypted. Do not claim container-extraction secrecy.
public final class HiddenChatStore {

    /// The Android H4 warning text, verbatim (ARSC `0x7f10094b`). Shown on
    /// the hidden-chats passcode setup screen (Worker 9). See the H4
    /// discussion above for what this store actually guarantees.
    public static let passcodeLossWarning = "Note: if you forget the passcode, you'll need to delete and reinstall the app. All hidden chats will be lost"

    /// Posted (main queue) after any add/remove/clear. `object` is nil
    /// (any store instance's write must refresh observers — 07-F13);
    /// `userInfo["accountId"]` carries the account id.
    public static let didChangeNotification = Notification.Name("SGHiddenChatStoreDidChange")

    /// The account this store belongs to (Telegram account id, `Int64`).
    public let accountId: Int64

    private let userDefaults: UserDefaults
    private let key: String
    private let filterKey: String
    private let cryptor: HiddenChatStoreCryptor
    private let queue = DispatchQueue(label: "SGHiddenChatStore.\(UUID().uuidString)", qos: .utility)

    /// - Parameters:
    ///   - accountId: the Telegram account id the hidden set belongs to.
    ///   - userDefaults: defaults to the app-group suite (shared with the
    ///     Notification Service and Share extensions), falling back to
    ///     `.standard` when the suite is unavailable — same fallback as
    ///     `SGSimpleSettings`.
    ///   - cryptor: how the stored blob is transformed. `.identity` (default)
    ///     stores cleartext; pass a passcode-derived cryptor to make the list
    ///     genuinely unrecoverable without the passcode (see H4 above).
    public init(accountId: Int64, userDefaults: UserDefaults? = nil, cryptor: HiddenChatStoreCryptor = IdentityHiddenChatStoreCryptor()) {
        self.accountId = accountId
        self.userDefaults = userDefaults ?? sgAppGroupUserDefaults()
        self.key = HiddenChatStore.key(forAccountId: accountId)
        self.filterKey = HiddenChatStore.filterKey(forAccountId: accountId)
        self.cryptor = cryptor
    }

    /// The defaults key for an account's hidden set. Exposed so the
    /// Notification Service / Share extensions and Worker 9 can address the
    /// same value without constructing a store.
    public static func key(forAccountId accountId: Int64) -> String {
        return "sgHiddenChats.\(accountId)"
    }

    /// The filter-readable index key (see header). Readable while locked
    /// and from extensions; this is THE source for all filtering.
    public static func filterKey(forAccountId accountId: Int64) -> String {
        return "sgHiddenChatFilter.\(accountId)"
    }

    private static func sharedDefaults(_ userDefaults: UserDefaults?) -> UserDefaults {
        return userDefaults ?? sgAppGroupUserDefaults()
    }

    /// PUBLIC FILTER API (locked-safe): the hidden peer-id set for
    /// filtering, without the passcode. Falls back to a cleartext legacy
    /// reveal blob (pre-passcode / pre-filter-index data) and backfills
    /// the index. An encrypted blob with no index (build-12 data) cannot
    /// be recovered while locked; it backfills on first unlocked read.
    public static func filterPeerIdSet(accountId: Int64, userDefaults: UserDefaults? = nil) -> Set<Int64> {
        let defaults = sharedDefaults(userDefaults)
        if let data = defaults.data(forKey: filterKey(forAccountId: accountId)),
           let ids = try? JSONDecoder().decode([Int64].self, from: data) {
            return Set(ids)
        }
        // Legacy: cleartext JSON or plain array under the reveal key.
        var legacy: Set<Int64>?
        if let data = defaults.data(forKey: key(forAccountId: accountId)),
           let ids = try? JSONDecoder().decode([Int64].self, from: data) {
            legacy = Set(ids)
        } else if let array = defaults.array(forKey: key(forAccountId: accountId)) as? [NSNumber] {
            legacy = Set(array.map { $0.int64Value })
        }
        if let legacy {
            if let encoded = try? JSONEncoder().encode(Array(legacy)) {
                defaults.set(encoded, forKey: filterKey(forAccountId: accountId))
            }
            return legacy
        }
        return []
    }

    /// True when a peer must be filtered out (locked-safe).
    public static func isHiddenForFiltering(peerIdValue: Int64, accountId: Int64, userDefaults: UserDefaults? = nil) -> Bool {
        return filterPeerIdSet(accountId: accountId, userDefaults: userDefaults).contains(peerIdValue)
    }

    /// All account ids that have a hidden list or filter index in the
    /// shared defaults. Passcode set/change/remove rewrite ALL of these
    /// (audit 08-F2), not just the current account.
    public static func allAccountIds(userDefaults: UserDefaults? = nil) -> [Int64] {
        let defaults = sharedDefaults(userDefaults)
        var result = Set<Int64>()
        for key in defaults.dictionaryRepresentation().keys {
            for prefix in ["sgHiddenChats.", "sgHiddenChatFilter."] where key.hasPrefix(prefix) {
                if let value = Int64(key.dropFirst(prefix.count)) {
                    result.insert(value)
                }
            }
        }
        return Array(result).sorted()
    }

    // MARK: - Reads

    /// The hidden peer-id values for this account, sorted for stable display.
    public func hiddenPeerIds() -> [Int64] {
        return Array(hiddenSet()).sorted()
    }

    /// FILTER set (locked-safe, from the filter index). This is what
    /// every filter site must use. The passcode-gated reveal list uses
    /// `hiddenPeerIds()` instead, which stays cryptor-gated.
    public func hiddenPeerIdSet() -> Set<Int64> {
        return HiddenChatStore.filterPeerIdSet(accountId: self.accountId, userDefaults: self.userDefaults)
    }

    /// Number of hidden chats for this account (filter index, locked-safe).
    public var count: Int {
        return hiddenPeerIdSet().count
    }

    /// True when `peerIdValue` is hidden (filter index; correct while
    /// the passcode session is locked — audit 08-F11).
    public func isHidden(peerIdValue: Int64) -> Bool {
        return hiddenPeerIdSet().contains(peerIdValue)
    }

    /// True when a reveal blob exists but cannot be decrypted/decoded
    /// with the current cryptor state (locked, or orphaned under an old
    /// passcode). Passcode rewrites abort on this instead of wiping the
    /// list by rewriting the empty read (audit 08-F2/F5).
    public func hasUnreadableStoredList() -> Bool {
        return queue.sync { () -> Bool in
            guard let data = self.userDefaults.data(forKey: self.key) else {
                return false
            }
            guard let plain = self.cryptor.decrypt(data) else {
                return true
            }
            return (try? JSONDecoder().decode([Int64].self, from: plain)) == nil
        }
    }

    // MARK: - Writes

    /// Hide the dialog. No-op when it is already hidden. Returns true when
    /// the set changed **and was persisted**; false when nothing changed,
    /// or when the cryptor refused the write (see the locked-cryptor rule
    /// in the header doc — the on-disk set is then unchanged).
    @discardableResult
    public func add(peerIdValue: Int64) -> Bool {
        return update { set in set.insert(peerIdValue).inserted }
    }

    /// Unhide the dialog. The chat reappears in the main list on the next
    /// reload; no message data was ever removed. No-op when it was not
    /// hidden. Returns true when the set changed and was persisted.
    @discardableResult
    public func remove(peerIdValue: Int64) -> Bool {
        return update { set in set.remove(peerIdValue) != nil }
    }

    /// Set the hidden state in one call (hide / unhide toggle target).
    @discardableResult
    public func setHidden(_ hidden: Bool, peerIdValue: Int64) -> Bool {
        return hidden ? add(peerIdValue: peerIdValue) : remove(peerIdValue: peerIdValue)
    }

    /// Replace the whole hidden set in a single write. Used by the
    /// passcode manager when it re-encrypts the list under a new passcode
    /// (one write, no intermediate empty state on disk, one notification).
    /// Returns true when the new set was persisted; false when the cryptor
    /// refused the write (locked-cryptor rule — the old set is untouched).
    @discardableResult
    public func replaceAll(peerIdValues: [Int64]) -> Bool {
        let written = queue.sync { () -> Bool in
            return self.writeLocked(Set(peerIdValues))
        }
        if written {
            postChange()
        }
        return written
    }

    /// Remove **all** hidden chats for this account. Destructive and
    /// irreversible — this is the "forgot the passcode" escape hatch
    /// (delete-and-reinstall equivalent for one account) and the only caller
    /// should be an explicit user-confirmed reset. Unhiding does not delete
    /// any message data; the chats simply reappear.
    public func removeAll() {
        queue.sync {
            self.userDefaults.removeObject(forKey: self.key)
            self.userDefaults.removeObject(forKey: self.filterKey)
        }
        postChange()
    }

    // MARK: - Private

    private func hiddenSet() -> Set<Int64> {
        return queue.sync { self.readLocked() }
    }

    private func readLocked() -> Set<Int64> {
        // Preferred format: JSON-encoded [Int64], optionally encrypted.
        if let data = self.userDefaults.data(forKey: self.key) {
            // Decrypt failure (locked cryptor, wrong key) reads as "no
            // hidden chats". Never fall back to decoding the raw blob: it
            // may be ciphertext, or cleartext written before a passcode
            // cryptor was set — either way it must not leak while locked.
            guard let plain = self.cryptor.decrypt(data) else {
                return []
            }
            if let ids = try? JSONDecoder().decode([Int64].self, from: plain) {
                let set = Set(ids)
                // Backfill/repair the filter index (build-12 migration:
                // first unlocked read makes filtering work while locked).
                if let encoded = try? JSONEncoder().encode(Array(set)) {
                    self.userDefaults.set(encoded, forKey: self.filterKey)
                }
                return set
            }
            return []
        }
        // Legacy format: a plain [Int64] array stored directly. Honoured
        // only when no passcode protects the list (audit 08-F6): with a
        // passcode set/locked it must not bypass the cryptor.
        guard self.cryptor.allowsLegacyCleartext else {
            return []
        }
        if let array = self.userDefaults.array(forKey: self.key) as? [Int64] {
            return Set(array)
        }
        if let numbers = self.userDefaults.array(forKey: self.key) as? [NSNumber] {
            return Set(numbers.map { $0.int64Value })
        }
        return []
    }

    @discardableResult
    private func update(_ mutate: (inout Set<Int64>) -> Bool) -> Bool {
        // Returns true only when the mutated set was actually persisted.
        // A refused write (locked cryptor) leaves the on-disk set
        // untouched and reports false, so callers never believe a hide /
        // unhide took effect when it did not.
        let changed = queue.sync { () -> Bool in
            // Never mutate from an unreadable blob: readLocked() would
            // return [] and the write would silently unhide everything
            // else (audit 08-F2). Locked writes are refused below anyway;
            // this also covers an orphaned/corrupt blob while unlocked.
            if let data = self.userDefaults.data(forKey: self.key) {
                guard let plain = self.cryptor.decrypt(data),
                      (try? JSONDecoder().decode([Int64].self, from: plain)) != nil else {
                    return false
                }
            }
            var set = self.readLocked()
            guard mutate(&set) else {
                return false
            }
            return self.writeLocked(set)
        }
        if changed {
            postChange()
        }
        return changed
    }

    /// Persist `set`. Returns false — writing nothing — when encoding
    /// fails or the cryptor refuses (`encrypt` returns `nil`, e.g. while
    /// locked). The old value stays on disk in that case. There is
    /// deliberately NO cleartext fallback here: storing the blob
    /// unencrypted because the cryptor was locked would silently
    /// downgrade an encrypted store.
    @discardableResult
    private func writeLocked(_ set: Set<Int64>) -> Bool {
        guard let encoded = try? JSONEncoder().encode(Array(set)) else {
            return false
        }
        guard let stored = self.cryptor.encrypt(encoded) else {
            return false
        }
        // Reveal blob + filter index together: filtering must never lag
        // a hide/unhide, and must keep working after re-lock.
        self.userDefaults.set(stored, forKey: self.key)
        self.userDefaults.set(encoded, forKey: self.filterKey)
        return true
    }

    private func postChange() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: HiddenChatStore.didChangeNotification, object: nil, userInfo: ["accountId": self.accountId])
        }
    }
}

/// Transforms the stored hidden-set blob. The default is the identity
/// transform (cleartext — see the H4 discussion on `HiddenChatStore`).
/// A passcode-derived implementation must be a symmetric transform whose key
/// is derived from the passcode at unlock time and **never persisted**:
/// forgetting the passcode then makes `decrypt` fail permanently, which is
/// what makes the Android H4 claim cryptographically true. `decrypt` must
/// return `nil` (not garbage) when the key is wrong, so a wrong passcode
/// reads as "no hidden chats" rather than corrupt data.
public protocol HiddenChatStoreCryptor {
    func encrypt(_ data: Data) -> Data?
    func decrypt(_ data: Data) -> Data?
    /// False when a passcode protects the list: legacy cleartext arrays
    /// are then refused on read (audit 08-F6).
    var allowsLegacyCleartext: Bool { get }
}

extension HiddenChatStoreCryptor {
    public var allowsLegacyCleartext: Bool { return true }
}

/// The default cryptor: no transformation. The hidden set is stored in
/// cleartext in the app-group container. See the H4 discussion on
/// `HiddenChatStore` — this meets Android's literal reinstall-loss claim
/// but not a cryptographic unrecoverability claim.
public struct IdentityHiddenChatStoreCryptor: HiddenChatStoreCryptor {
    public init() {}
    public func encrypt(_ data: Data) -> Data? { return data }
    public func decrypt(_ data: Data) -> Data? { return data }
}
