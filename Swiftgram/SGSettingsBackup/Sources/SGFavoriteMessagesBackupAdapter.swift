import Foundation
import SGFavoriteMessages

/// The one-line link between Worker 13's store and this module's backup.
///
/// Register at the place that creates the per-account
/// `FavoriteMessagesStore` (Worker 13's integration step 2 — keep it on
/// the shared account context, next to the other SG stores):
///
/// ```swift
/// SGSettingsBackupProviders.favoriteMessageCategoriesProvider =
///     SGFavoriteMessagesBackupAdapter(accountId: account.id, store: store)
/// ```
///
/// `FavoriteMessagesStore.accountId` is private, so the account id is
/// passed in — the caller already has it, it created the store with it.
/// The adapter only uses the store's public API (`listCategories`,
/// `messagesInCategory`, `isEnabled`, `replaceDocument`, `resetAll`),
/// rebuilding the `FavoriteMessagesDocument` for export from those
/// snapshots; the store's file path and auth data are never involved.
///
/// Account rule: a backup restores only into the store of the account it
/// was exported from. A mismatch is refused by `sgImportFavoriteMessages`
/// (returns `false`; the caller reports it as a skipped section), per
/// Worker 13's `FavoriteMessagesBackupSchema` recommendation.
public final class SGFavoriteMessagesBackupAdapter: SGFavoriteMessageCategoriesProvider {

    private let accountId: Int64
    private let store: FavoriteMessagesStore

    public init(accountId: Int64, store: FavoriteMessagesStore) {
        self.accountId = accountId
        self.store = store
    }

    public var sgFavoriteMessagesAccountId: Int64 {
        return accountId
    }

    public func sgExportFavoriteMessages() -> FavoriteMessagesBackupSchema.Backup {
        let categories = store.listCategories()
        var tags: [String: [String]] = [:]
        for category in categories {
            for ref in store.messagesInCategory(category.id) {
                tags[ref.stringKey, default: []].append(category.id)
            }
        }
        let document = FavoriteMessagesDocument(
            isEnabled: store.isEnabled,
            categories: categories,
            tags: tags
        )
        return FavoriteMessagesBackupSchema.exportBackup(accountId: accountId, document: document)
    }

    public func sgImportFavoriteMessages(_ backup: FavoriteMessagesBackupSchema.Backup) -> Bool {
        guard backup.accountId == accountId else {
            return false
        }
        // Audit 14 C2 (import side): drop tags referencing currently
        // hidden chats (all tags while the passcode session is locked
        // and the hidden set is indeterminable) so a restore can never
        // resurrect hidden-chat references. Export already filters;
        // this covers old/hand-edited files.
        var backup = backup
        let filter = SGSettingsBackupSnapshot.hiddenPeerFilter()
        backup.tags = backup.tags.filter { filter.allows(peerId: $0.peerId) }
        guard let document = FavoriteMessagesBackupSchema.importBackup(backup) else {
            return false
        }
        // Replace (not merge): `replaceDocument` prunes tags pointing at
        // unknown categories and keeps category ids verbatim, so tags keep
        // resolving after the restore.
        store.replaceDocument(document)
        return true
    }

    public func sgResetFavoriteMessages() {
        store.resetAll()
    }
}
