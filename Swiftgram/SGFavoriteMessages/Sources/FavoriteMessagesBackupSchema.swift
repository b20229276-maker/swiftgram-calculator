import Foundation

/// Backup / restore JSON shape for Favourite Messages — the coordination
/// point with Worker 12 (settings backup/restore).
///
/// Worker 12 owns the backup file, the export/import UI and the restore
/// policy. This file is the contract both sides code against; do NOT
/// change a field name or meaning without agreeing it with Worker 12,
/// because backups written by one build must restore on another.
///
/// ## Envelope (what Worker 12 embeds in the backup file)
///
/// ```json
/// {
///   "sgFavoriteMessagesBackupVersion": 1,
///   "accountId": 123456789,
///   "categories": [
///     { "id": "3F2A…", "name": "Work", "createdAt": 1796000000, "sortOrder": 0 }
///   ],
///   "tags": [
///     { "peerId": 123456789, "messageId": 42, "categoryIds": ["3F2A…"] }
///   ],
///   "isEnabled": true
/// }
/// ```
///
/// ## Field contract
///
/// - `sgFavoriteMessagesBackupVersion`: `1`. Bump only together with a
///   migration in `FavoriteMessagesStore.decodeDocument(_:)`; older
///   readers must reject (not silently reinterpret) a newer version.
/// - `accountId`: the account's raw id (Int64). Restore targets the
///   store for that account; restoring into a different account is a
///   Worker-12 policy decision (recommended: refuse, or re-scope only
///   on explicit user confirmation — category ids stay the same, but
///   message refs belong to the original account's Saved Messages).
/// - `categories`: array of `FavoriteMessageCategory` — `id` (UUID
///   string), `name` (user text, may duplicate), `createdAt` (unix
///   seconds), `sortOrder` (0-based display order). The `id` is the
///   stable key: restores must preserve it verbatim so tags keep
///   resolving; never regenerate ids on import.
/// - `tags`: one entry per tagged message — `peerId` (Int64, raw peer
///   id), `messageId` (Int32 within that peer), `categoryIds` (array of
///   category `id`s; a message may be in several categories). This is
///   the flat form of `FavoriteMessagesDocument.tags` (which is keyed
///   `"<peerId>:<messageId>"` internally — the flat array is the
///   on-the-wire shape because it survives JSON key-ordering and is
///   easier for Worker 12 to merge/diff).
/// - `isEnabled`: the `Enable Favorite Messages` master toggle.
///
/// ## Restore policy — REPLACE (decided; W12's call stands, 2026-12-07)
///
/// Restore replaces the stored document wholesale via
/// `FavoriteMessagesStore.replaceDocument(_:)`, which prunes tags
/// pointing at unknown categories. A restore that merged by `id`
/// instead would silently resurrect categories the user deleted before
/// exporting, so merge-by-id (same id → keep the newer `name`) and
/// tag-union across restore are NOT the policy — they remain possible
/// later using the same primitives, but are not what a restore does
/// today. (Within one imported file, duplicate `TagEntry`s for the same
/// message are still unioned — see `importBackup` — so a hand-edited
/// file cannot silently drop a message's categories.)
/// - Do NOT export the store's internal file path or the account's
///   auth data. The backup contains only category names and message
///   references — no message text, no media.
///
/// ## What is deliberately NOT in the backup
///
/// Message contents (text/media) — those live in Telegram's cloud and
/// in Postbox; FM only stores *references*. A backup restored onto an
/// account that no longer has a message simply drops that ref at
/// resolve time (see `FavoriteMessagesStore` — the UI resolves refs and
/// skips missing messages).
public enum FavoriteMessagesBackupSchema {
    /// Current backup envelope version. Must equal
    /// `FavoriteMessagesStore.schemaVersion` while both are v1.
    public static let backupVersion = 1

    /// One tagged message, as it appears in the backup file.
    public struct TagEntry: Codable, Equatable {
        public var peerId: Int64
        public var messageId: Int32
        public var categoryIds: [String]

        public init(peerId: Int64, messageId: Int32, categoryIds: [String]) {
            self.peerId = peerId
            self.messageId = messageId
            self.categoryIds = categoryIds
        }
    }

    /// The whole FM section of a backup file.
    public struct Backup: Codable, Equatable {
        public var sgFavoriteMessagesBackupVersion: Int
        public var accountId: Int64
        public var categories: [FavoriteMessageCategory]
        public var tags: [TagEntry]
        public var isEnabled: Bool

        public init(accountId: Int64, categories: [FavoriteMessageCategory], tags: [TagEntry], isEnabled: Bool) {
            self.sgFavoriteMessagesBackupVersion = FavoriteMessagesBackupSchema.backupVersion
            self.accountId = accountId
            self.categories = categories
            self.tags = tags
            self.isEnabled = isEnabled
        }
    }

    /// Builds a backup section from a live store snapshot.
    public static func exportBackup(accountId: Int64, document: FavoriteMessagesDocument) -> Backup {
        let tags = document.tags.compactMap { (key, categoryIds) -> TagEntry? in
            guard let ref = FavoriteMessageRef(stringKey: key) else { return nil }
            return TagEntry(peerId: ref.peerId, messageId: ref.messageId, categoryIds: categoryIds)
        }
        return Backup(accountId: accountId, categories: document.categories, tags: tags, isEnabled: document.isEnabled)
    }

    /// Converts a backup section back into a store document. Returns nil
    /// when the version is newer than this build understands.
    /// Duplicate tag entries for one message (possible in a hand-edited
    /// file; the exporter never writes them) are UNIONED, not overwritten,
    /// so no category is silently lost — R5 fix, 2026-12-07.
    public static func importBackup(_ backup: Backup) -> FavoriteMessagesDocument? {
        guard backup.sgFavoriteMessagesBackupVersion <= backupVersion else {
            return nil
        }
        var tags: [String: [String]] = [:]
        for entry in backup.tags {
            let key = FavoriteMessageRef(peerId: entry.peerId, messageId: entry.messageId).stringKey
            var merged = tags[key] ?? []
            for categoryId in entry.categoryIds where !merged.contains(categoryId) {
                merged.append(categoryId)
            }
            tags[key] = merged
        }
        return FavoriteMessagesDocument(
            schemaVersion: backup.sgFavoriteMessagesBackupVersion,
            isEnabled: backup.isEnabled,
            categories: backup.categories,
            tags: tags
        )
    }
}
