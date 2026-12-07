import Foundation

/// Pure, dependency-free filtering helpers for hidden accounts.
///
/// These operate on plain `(accountId: Int64, ...)` tuples so call sites
/// in TelegramUI / TelegramCore-adjacent code can filter without importing
/// `SGHiddenAccounts` into a hot path or converting to `AccountRecordId`
/// first. The store (`SGHiddenAccounts.shared`) is the source of truth;
/// these helpers only apply it.
///
/// Leak-suppression rules (see `SGHiddenAccounts` and the w10 report):
/// 1. A hidden account never appears in any account list the user can see
///    (switcher rows, tab-bar account menu, share-sheet account picker,
///    backup list, session list).
/// 2. A hidden account's unread count never contributes to any badge sum
///    (switcher row badge, Settings tab-bar avatar badge). The app-icon
///    badge needs no change: `ApplicationContext.applicationBadge` is
///    current-account-only, and the current account can never be hidden.
/// 3. A hidden (or muted) account never produces a push / in-app
///    notification. Push suppression lives in the NotificationService
///    extension; in-app suppression lives in `SharedNotificationManager`.
/// 4. Background maintenance (cleanup, cache clearing, sync) is NOT
///    filtered: hiding is UI-only and the account must keep working
///    normally when it is shown again.
public enum SGHiddenAccountFiltering {

    /// Visible subset of account ids, preserving the caller's order.
    /// The current account is always kept (see `SGHiddenAccounts`).
    public static func visibleAccountIds(
        from allAccountIds: [Int64],
        currentAccountId: Int64?,
        hiddenAccountIds: Set<Int64>
    ) -> [Int64] {
        return allAccountIds.filter { id in
            if let currentAccountId = currentAccountId, id == currentAccountId {
                return true
            }
            return !hiddenAccountIds.contains(id)
        }
    }

    /// Generic row filter: keep elements whose account id is visible.
    /// Use at UI iteration sites that hold richer rows than a bare id,
    /// e.g. `[(AccountContext, EnginePeer, Int32)]` in
    /// `activeAccountsAndPeers` — pass `id: { $0.0.account.id.int64 }`.
    public static func visibleElements<Element>(
        _ elements: [Element],
        id: (Element) -> Int64,
        currentAccountId: Int64?,
        hiddenAccountIds: Set<Int64>
    ) -> [Element] {
        return elements.filter { element in
            let elementId = id(element)
            if let currentAccountId = currentAccountId, elementId == currentAccountId {
                return true
            }
            return !hiddenAccountIds.contains(elementId)
        }
    }

    /// Sum of unread counts, counting only visible accounts. Use for every
    /// badge that aggregates across accounts (Settings tab-bar avatar
    /// badge, any "other accounts" total). Per-account row badges are
    /// handled by rule 1: the row itself is filtered out, so its badge
    /// never renders.
    public static func visibleUnreadTotal(
        _ unreadByAccount: [(accountId: Int64, unread: Int32)],
        hiddenAccountIds: Set<Int64>
    ) -> Int32 {
        var total: Int32 = 0
        for entry in unreadByAccount where !hiddenAccountIds.contains(entry.accountId) {
            total += entry.unread
        }
        return total
    }

    /// Whether a notification for this account may be delivered at all.
    /// Hidden OR muted suppresses. (Same predicate as
    /// `SGHiddenAccounts.shouldSuppressNotification`, as a static for
    /// extension / non-`shared` call sites.)
    public static func mayDeliverNotification(
        forAccountId accountId: Int64,
        hiddenAccountIds: Set<Int64>,
        mutedAccountIds: Set<Int64>
    ) -> Bool {
        return !hiddenAccountIds.contains(accountId) && !mutedAccountIds.contains(accountId)
    }
}
