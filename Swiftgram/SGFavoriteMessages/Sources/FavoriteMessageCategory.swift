import Foundation

/// A reference to one Telegram message, stable across app launches.
///
/// Android FM tags live on Saved Messages, whose messages all belong to the
/// user's own peer, but the reference is deliberately peer-scoped so the
/// store stays correct if categories are ever extended to other chats:
/// a message id alone is only unique within its peer.
///
/// - `peerId`: the raw `EnginePeer.Id` value (`PeerId`'s underlying Int64;
///   namespace + id packed as in Postbox). For Saved Messages this is the
///   account's own peer id.
/// - `messageId`: the `MessageId.id` (Int32) within that peer.
///
/// The store deliberately does NOT import Postbox or TelegramCore (see the
/// Postbox → TelegramEngine refactor rules in the repo root `CLAUDE.md`:
/// new modules must not add Postbox imports, and must never typealias
/// `Postbox`/`Account`/`MediaBox`). Callers convert from `EngineMessage`
/// (`message.id.peerId` / `message.id.id`) at the boundary; this module
/// only ever sees plain integers.
public struct FavoriteMessageRef: Hashable, Codable, Equatable {
    public var peerId: Int64
    public var messageId: Int32

    public init(peerId: Int64, messageId: Int32) {
        self.peerId = peerId
        self.messageId = messageId
    }
}

/// One favourite-message category (Android: `TurboFMCategories`,
/// `TurboAddFavoriteMessageCat`, `TurboEditFMCatName`, `TurboDeleteFMCat`).
///
/// `id` is a UUID string generated at creation time. It is stable across
/// rename, backup/restore and reinstall-from-backup, so Worker 12's backup
/// can reference categories by id (see `FavoriteMessagesBackupSchema`).
/// Names are user text; they are NOT unique — two categories may share a
/// name, exactly as Android allows duplicate category names. `sortOrder`
/// is the manual order shown in the category list (0-based, dense).
public struct FavoriteMessageCategory: Identifiable, Hashable, Codable, Equatable {
    public var id: String
    public var name: String
    public var createdAt: Date
    public var sortOrder: Int

    public init(id: String = UUID().uuidString, name: String, createdAt: Date = Date(), sortOrder: Int = 0) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.sortOrder = sortOrder
    }
}

/// The whole persisted document for one account.
///
/// One file per account (`sg-favorite-messages-<accountId>.json`, see
/// `FavoriteMessagesStore`), so hiding / switching accounts never leaks
/// another account's categories, and deleting an account's local data can
/// drop exactly its file. `isEnabled` is the Android
/// `Enable Favorite Messages` master toggle (ARSC `0x7f100f16`); when it is
/// off, the UI hides the FM entry points but the data is kept, so turning
/// it back on restores everything.
///
/// `tags` maps a message to the ids of the categories it belongs to.
/// A message may sit in several categories at once (Android
/// `TurboAddToFMCat` / `TurboDeleteFromFMCat` are per-category add/remove).
/// Tag keys are encoded as `"<peerId>:<messageId>"`; see
/// `FavoriteMessageRef.stringKey` / `init?(stringKey:)`.
public struct FavoriteMessagesDocument: Codable, Equatable {
    public var schemaVersion: Int
    public var isEnabled: Bool
    public var categories: [FavoriteMessageCategory]
    public var tags: [String: [String]]

    public init(
        schemaVersion: Int = FavoriteMessagesStore.schemaVersion,
        isEnabled: Bool = true,
        categories: [FavoriteMessageCategory] = [],
        tags: [String: [String]] = [:]
    ) {
        self.schemaVersion = schemaVersion
        self.isEnabled = isEnabled
        self.categories = categories
        self.tags = tags
    }

    public static func empty() -> FavoriteMessagesDocument {
        return FavoriteMessagesDocument()
    }
}

public extension FavoriteMessageRef {
    /// `"123456789:42"` — the dictionary key used in `FavoriteMessagesDocument.tags`.
    var stringKey: String {
        return "\(peerId):\(messageId)"
    }

    init?(stringKey: String) {
        let parts = stringKey.split(separator: ":", maxSplits: 1)
        guard parts.count == 2, let peerId = Int64(parts[0]), let messageId = Int32(parts[1]) else {
            return nil
        }
        self.init(peerId: peerId, messageId: messageId)
    }
}
