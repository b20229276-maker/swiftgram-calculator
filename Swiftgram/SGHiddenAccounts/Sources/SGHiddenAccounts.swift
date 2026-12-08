import Foundation
import SGAppGroupIdentifier

/// Hidden accounts (Android H2) + per-account mute (Android H9, mute part only).
///
/// Android spec: `~/workspace/swiftgram/analysis/APK_FEATURE_INVENTORY.md`
/// §3.2 H2 / H9. Evidence strings (ARSC):
/// - H2 "Hidden Accounts" (`0x7f1015c0`), "Hide Account(s)" (`0x7f102b00/01`),
///   "Hide accounts" (`0x7f100083`), dex `TurboHideAccounts` / `TurboHideAccount`
///   / `TurboShowAccount` / `account_hide`.
/// - H2 notice: **"The account was hidden by the user"** (`0x7f1015be`).
/// - H9 "Mute/Unmute Account" (`0x7f102b0c/4b`), dex `TurboMuteAccount` /
///   `TurboUnmuteAccount`. ("Turn off Account" / `TurboTurnOffAccount` is the
///   G7-Hard connection-suspension item and is OUT OF SCOPE here — see
///   `CLAUDE.md` in this module.)
///
/// What "hidden" means, exactly:
/// - The account stays logged in locally. Nothing is logged out, nothing is
///   deleted, background sync keeps running. Hiding is a **UI-only**
///   invisibility: the account row disappears from the account switcher and
///   it is skipped in UI account iteration, badge sums and push delivery, so
///   no surface leaks that the account exists.
/// - This is NOT `hideAccountInNotifications` (`SGSimpleSettings`, a
///   notifications-only flag that merely omits the account *name* from a
///   notification). A hidden account gets **no notification at all** and no
///   badge contribution. Do not confuse the two flags.
///
/// Identity: accounts are identified by `AccountRecordId.int64`
/// (`submodules/TelegramCore/Sources/AccountManager/AccountRecord.swift`:
/// `AccountRecordId` wraps a raw `Int64`). This module deliberately takes
/// plain `Int64` ids and depends on **no** TelegramCore/Postbox type, so it
/// stays importable from the app, the NotificationService extension and
/// SwiftUI-free Swiftgram modules alike. Call sites convert:
/// `account.id.int64` in, `AccountRecordId(rawValue:)` out.
///
/// Storage: app-group `UserDefaults` (suite `sgAppGroupIdentifier()`), the
/// same suite `SGSimpleSettings` and the NotificationService extension use
/// (`Telegram/NotificationService/Sources/NotificationService.swift` reads
/// `hideAccountInNotifications` from it). The extension is a separate
/// process, so values are read fresh from `UserDefaults` on every call —
/// there is deliberately NO in-memory cache in this module, or the
/// extension would read stale state. Read-modify-write is serialised with
/// an `NSLock` inside this process only; cross-process races resolve to
/// last-write-wins on a small id set, which is acceptable.
///
/// Passcode: this module stores NO passcode and gates NOTHING. Hiding is a
/// primitive; the UI that calls `setHidden(_:hidden:currentAccountId:)` to
/// *show* an account again MUST gate that call behind the hidden-chats
/// passcode (H1/H8, owned by the hidden-chats worker). Hiding the account
/// in the first place needs no gate — it only makes an account harder to
/// reach, never easier. Do NOT ship Hide without the gated reveal UI (see
/// `CLAUDE.md`): a hidden account with no reveal path is unreachable in-app.
public final class SGHiddenAccounts {
    public static let shared = SGHiddenAccounts()

    /// Posted on `NotificationCenter.default` (in-process only) after any
    /// mutation, so switcher/badge UI can reload. Cross-process (app <->
    /// NotificationService) there is no signal and none is needed: the
    /// extension reads the store fresh on every notification.
    public static let didChangeNotification = Notification.Name("SGHiddenAccountsDidChange")

    /// App-group keys. Single source of truth — the NotificationService
    /// patch proposal reads these same keys via this module, never via
    /// duplicated string literals.
    public static let hiddenAccountIdsKey = "sgHiddenAccountIds"
    public static let mutedAccountIdsKey = "sgMutedAccountIds"

    private let lock = NSLock()
    private let userDefaults: UserDefaults

    public init(userDefaults: UserDefaults? = nil) {
        // Same fallback as SGSimpleSettings: group suite, else .standard.
        self.userDefaults = userDefaults ?? sgAppGroupUserDefaults()
    }

    // MARK: - Raw id-set access

    private func readIds(forKey key: String) -> Set<Int64> {
        // Stored as [Int64]; read back via NSNumber so a bridged array
        // ([NSNumber]) and a plain array both decode.
        guard let array = self.userDefaults.array(forKey: key) else {
            return []
        }
        var result = Set<Int64>()
        for value in array {
            if let number = value as? NSNumber {
                result.insert(number.int64Value)
            } else if let intValue = value as? Int64 {
                result.insert(intValue)
            }
        }
        return result
    }

    private func writeIds(_ ids: Set<Int64>, forKey key: String) {
        // Sorted for a stable, human-readable plist.
        self.userDefaults.set(ids.sorted(), forKey: key)
        // Audit 09 R2: flush so the NotificationService extension process
        // cannot read the pre-hide set for a push arriving in the same
        // instant as the hide. Deprecated but functional.
        self.userDefaults.synchronize()
    }

    // MARK: - Hidden accounts (H2)

    /// All currently hidden account ids (raw `AccountRecordId.int64`).
    public var hiddenAccountIds: Set<Int64> {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.readIds(forKey: Self.hiddenAccountIdsKey)
    }

    /// True when this account is hidden. A hidden account stays logged in;
    /// it is only invisible in UI, badges and push.
    public func isAccountHidden(_ accountId: Int64) -> Bool {
        return self.hiddenAccountIds.contains(accountId)
    }

    /// Hide or show an account.
    ///
    /// - Parameters:
    ///   - accountId: raw `AccountRecordId.int64` of the account.
    ///   - hidden: `true` to hide, `false` to show.
    ///   - currentAccountId: raw id of the currently active account. The
    ///     active account can NEVER be hidden: hiding it would strand the
    ///     user on an invisible account with no switcher row to leave it
    ///     from. Hiding the current account returns `false` and changes
    ///     nothing. Callers must also refuse to hide when there is no
    ///     current account id known (pass `nil` only when the caller has
    ///     already established this is not the active account).
    /// - Returns: `true` when the stored set changed (or was already in
    ///   the requested state), `false` when the request was refused
    ///   (attempt to hide the active account).
    @discardableResult
    public func setHidden(_ accountId: Int64, hidden: Bool, currentAccountId: Int64?) -> Bool {
        if hidden, let currentAccountId = currentAccountId, accountId == currentAccountId {
            return false
        }
        self.lock.lock()
        var ids = self.readIds(forKey: Self.hiddenAccountIdsKey)
        // Self-heal: a stale entry for the current account (written before
        // this guard existed) is dropped on any write.
        if let currentAccountId = currentAccountId {
            ids.remove(currentAccountId)
        }
        if hidden {
            ids.insert(accountId)
        } else {
            ids.remove(accountId)
        }
        self.writeIds(ids, forKey: Self.hiddenAccountIdsKey)
        // Unlock BEFORE posting: an observer may read the store, and
        // NSLock is non-recursive — posting while locked would deadlock.
        self.lock.unlock()
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        return true
    }

    /// The visible subset of `allAccountIds`, in the caller's order. The
    /// current account is always included even if a stale store entry
    /// names it (defence in depth for the invariant above).
    public func visibleAccounts(from allAccountIds: [Int64], currentAccountId: Int64?) -> [Int64] {
        let hidden = self.hiddenAccountIds
        return allAccountIds.filter { id in
            if let currentAccountId = currentAccountId, id == currentAccountId {
                return true
            }
            return !hidden.contains(id)
        }
    }

    /// Audit 09 B7: drop hidden/muted ids that no longer correspond to an
    /// account record (logged out and deleted, or removed from the app),
    /// so counts derived from `hiddenAccountIds` cannot disagree with the
    /// reveal list forever and a stale id is not stuck un-unhideable.
    /// Callers must pass the ids of ALL account records (including
    /// logged-out ones, whose hidden state must survive a session
    /// restore), never only the currently-loaded contexts — pruning
    /// against a partial list would silently unhide a live account.
    /// Returns true when anything was pruned.
    @discardableResult
    public func pruneStaleIds(liveAccountRecordIds: Set<Int64>) -> Bool {
        self.lock.lock()
        var changed = false
        for key in [Self.hiddenAccountIdsKey, Self.mutedAccountIdsKey] {
            let ids = self.readIds(forKey: key)
            let kept = ids.intersection(liveAccountRecordIds)
            if kept != ids {
                self.writeIds(kept, forKey: key)
                changed = true
            }
        }
        self.lock.unlock()
        if changed {
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
        return changed
    }

    // MARK: - Per-account mute (H9, mute part only)

    /// All currently muted account ids (raw `AccountRecordId.int64`).
    /// Mute is independent of hiding: any account, visible or hidden, can
    /// be muted. Muting suppresses push notifications and incoming-call
    /// ringing for that account; it does NOT hide the account. (The
    /// shipped tab-avatar badge sum also excludes muted accounts —
    /// audit 09 R4: this doc previously claimed otherwise.)
    public var mutedAccountIds: Set<Int64> {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.readIds(forKey: Self.mutedAccountIdsKey)
    }

    /// True when this account is muted (H9 "Mute Account").
    public func isAccountMuted(_ accountId: Int64) -> Bool {
        return self.mutedAccountIds.contains(accountId)
    }

    /// Mute or unmute an account (H9 "Mute/Unmute Account"). Unlike
    /// hiding, muting the active account is allowed.
    public func setMuted(_ accountId: Int64, muted: Bool) {
        self.lock.lock()
        var ids = self.readIds(forKey: Self.mutedAccountIdsKey)
        if muted {
            ids.insert(accountId)
        } else {
            ids.remove(accountId)
        }
        self.writeIds(ids, forKey: Self.mutedAccountIdsKey)
        // Unlock BEFORE posting: an observer may read the store, and
        // NSLock is non-recursive — posting while locked would deadlock.
        self.lock.unlock()
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
    }

    // MARK: - Suppression decisions (the leak rules, in one place)

    /// Push/notification suppression: suppress when the account is hidden
    /// OR muted. This is the single predicate the NotificationService
    /// extension and `SharedNotificationManager` must use — a hidden
    /// account that still buzzes, or a muted account that still buzzes,
    /// has leaked.
    public func shouldSuppressNotification(forAccountId accountId: Int64) -> Bool {
        return self.isAccountHidden(accountId) || self.isAccountMuted(accountId)
    }

    /// Badge suppression: suppress when the account is hidden. NOTE
    /// (audit 09 R4): the one shipped cross-account badge sum
    /// (`PeerInfoScreen` tab avatar) excludes muted accounts as well;
    /// this predicate alone does not describe that sum. Callers summing
    /// badges must apply `shouldSuppressNotification` if they want the
    /// shipped behaviour.
    public func shouldSuppressBadge(forAccountId accountId: Int64) -> Bool {
        return self.isAccountHidden(accountId)
    }
}
