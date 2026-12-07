import Foundation

/// Per-account registry for `FavoriteMessagesStore`.
///
/// Call sites use `FavoriteMessagesStores.store(forAccountId:)` instead of
/// constructing a store ad hoc or reaching for a shared-context property:
///
/// ```swift
/// let fmStore = FavoriteMessagesStores.store(forAccountId: context.account.id.int64)
/// ```
///
/// Why a registry, and why not the ad-hoc pattern other SG stores use
/// (`HiddenChatStore(accountId:)` constructed fresh at each call site)?
/// `FavoriteMessagesStore` keeps its whole document in memory and
/// persists it on every mutation. Two live instances for the same account
/// load the same file, mutate different in-memory copies, and the later
/// persist silently drops the earlier one's changes (lost update — e.g.
/// the context menu tags a message while the FM screen deletes a
/// category). The registry guarantees exactly one in-memory document per
/// account, so the context menu, the FM screen and the backup exporter
/// always observe and mutate the same store.
///
/// Why not `context.sharedContext.favoriteMessagesStore` (the property
/// the original w13 patch proposals assumed)? That property was never
/// created: adding it means editing `SharedAccountContext.swift`, which
/// is owned by the w8–w10 coordinator, and no other SG store is exposed
/// that way either — they are all reached from the account id at the call
/// site (`context.account.id.int64`, verified in `ChatContextMenus.swift`
/// and `PeerInfoScreen.swift`). The registry needs no shared-context
/// change and no new `AccountContext` API. Do NOT reintroduce the
/// shared-context property without updating every call site in
/// `analysis/patches/w13-*.patch.txt`.
///
/// Threading: safe from any thread (single lock around the dictionary;
/// the store itself serialises its own mutations).
///
/// Backup registration: this module is Foundation-only by design and
/// must NOT import `SGSettingsBackup` — that module already depends on
/// this one, so importing it back would be a circular dependency. The
/// backup adapter (`SGFavoriteMessagesBackupAdapter`, in
/// `SGSettingsBackup`) therefore cannot be registered from here. The
/// one-line registration
/// `SGSettingsBackupProviders.favoriteMessageCategoriesProvider =
/// SGFavoriteMessagesBackupAdapter(accountId: accountId, store: store)`
/// belongs at a site that can see both modules (the integrator /
/// w8–w10 coordinator, e.g. next to the shared account context
/// creation). Until it lands, the FM section stays omitted on export and
/// reported skipped on import, as designed — see
/// `apply-backup-fav-w12-w13.md` §"NOT applied" (3).
public enum FavoriteMessagesStores {
    private static let lock = NSLock()
    private static var stores: [Int64: FavoriteMessagesStore] = [:]

    /// Returns the single shared store for `accountId`, creating it (and
    /// loading its `sg-favorite-messages-<accountId>.json` file) on first
    /// access. The same instance is returned on every later call for the
    /// same account, for the lifetime of the process.
    public static func store(forAccountId accountId: Int64) -> FavoriteMessagesStore {
        lock.lock()
        defer { lock.unlock() }
        if let existing = stores[accountId] {
            return existing
        }
        let created = FavoriteMessagesStore(accountId: accountId)
        stores[accountId] = created
        return created
    }
}
