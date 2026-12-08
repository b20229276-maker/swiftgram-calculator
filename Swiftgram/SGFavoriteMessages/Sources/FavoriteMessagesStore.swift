import Foundation

/// Local category store for Favourite Messages (categorised Saved Messages).
///
/// Android spec (APK_FEATURE_INVENTORY.md §3.4, "Favourite messages (FM)"):
/// `TurboFavoriteMessage`, `TurboAddFavoriteMessageCat` (create category),
/// `TurboAddToFMCat` / `TurboDeleteFromFMCat` (tag / untag a message),
/// `TurboEditFMCatName`, `TurboFMCategories`, `TurboFMAllMessages`,
/// `TurboFMNotCatMessages` (uncategorised), `TurboFMNoFM` (empty state),
/// `Enable Favorite Messages` (ARSC `0x7f100f16`), `Favorite messages`
/// (ARSC `0x7f102510`).
///
/// Storage: a versioned JSON document (`FavoriteMessagesDocument`) in
/// Application Support, one file per account. Deliberately NOT Postbox:
/// FM data is purely local mod metadata (it must survive a Postbox reset
/// and must never be synced to the server), and the repo's Postbox →
/// TelegramEngine refactor forbids new Postbox imports in consumer
/// modules. JSON also makes Worker 12's backup/restore trivial — the
/// backup envelope reuses the same Codable types (see
/// `FavoriteMessagesBackupSchema`).
///
/// Threading: every public method is safe from any thread. All state
/// mutations run on a private serial queue; reads return a snapshot taken
/// on that queue. Callers must NOT cache the returned arrays and mutate
/// them — treat every return value as a snapshot.
///
/// What this store does NOT do (by design):
/// - It does not fetch message contents. `messagesInCategory(_:)` and
///   `uncategorisedMessages` return *references*; the UI resolves them to
///   `EngineMessage`s via TelegramCore (messages that no longer exist —
///   deleted, or never synced — are dropped by the resolver, not here).
///   `uncategorisedMessages` therefore needs the caller to supply the
///   current set of Saved Messages refs (see its documentation).
/// - It does not enforce the enabled toggle on writes. The toggle gates
///   the UI entry points; the store keeps data while disabled so nothing
///   is lost by flipping it off and on.
public final class FavoriteMessagesStore {
    /// Current document version. Bump only with a migration in
    /// `decodeDocument(_:)`; v1 is the first shipped shape.
    public static let schemaVersion = 1

    /// File-name prefix; full name is `sg-favorite-messages-<accountId>.json`.
    public static let fileNamePrefix = "sg-favorite-messages-"

    private let accountId: Int64
    private let fileURL: URL
    private let queue = DispatchQueue(label: "org.swiftgram.SGFavoriteMessages.store", qos: .userInitiated)
    private var document: FavoriteMessagesDocument

    // MARK: - Init / persistence

    /// - Parameters:
    ///   - accountId: the account's raw id (`Account.id`, Int64). Scopes
    ///     the file, so accounts never share categories.
    ///   - directory: folder holding the JSON file. Defaults to
    ///     `Application Support/Swiftgram`; pass a temp directory in tests.
    public init(accountId: Int64, directory: URL? = nil) {
        self.accountId = accountId
        let base = directory ?? FavoriteMessagesStore.defaultDirectory()
        self.fileURL = base.appendingPathComponent("\(Self.fileNamePrefix)\(accountId).json")
        self.document = Self.load(from: fileURL)
    }

    public static func defaultDirectory() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = appSupport.appendingPathComponent("Swiftgram", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// The file this store persists to (for backup, diagnostics, deletion).
    public var persistenceFileURL: URL { fileURL }

    private static func load(from url: URL) -> FavoriteMessagesDocument {
        guard let data = try? Data(contentsOf: url) else {
            return FavoriteMessagesDocument.empty()
        }
        return decodeDocument(data) ?? FavoriteMessagesDocument.empty()
    }

    /// Decodes a document, tolerating older shapes. Unknown future
    /// `schemaVersion`s are NOT silently dropped: decoding fails (returns
    /// nil) and the caller keeps an empty document rather than corrupting
    /// data it does not understand. Add a migration branch here when v2
    /// ships; never mutate the file in place on a failed decode.
    static func decodeDocument(_ data: Data) -> FavoriteMessagesDocument? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let doc = try? decoder.decode(FavoriteMessagesDocument.self, from: data) else {
            return nil
        }
        guard doc.schemaVersion >= 1, doc.schemaVersion <= schemaVersion else {
            return nil
        }
        var clean = doc
        clean.categories = Self.dedupedCategories(clean.categories)
        return clean
    }

    private func persistLocked() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(document) else {
            return
        }
        // Atomic write: a crash mid-write leaves the previous file intact.
        try? data.write(to: fileURL, options: [.atomic])
    }

    private func mutate(_ change: (inout FavoriteMessagesDocument) -> Void) {
        queue.sync {
            change(&document)
            persistLocked()
        }
    }

    private func snapshot() -> FavoriteMessagesDocument {
        return queue.sync { document }
    }

    // MARK: - Master toggle (Android: "Enable Favorite Messages")

    /// The master toggle. Default `true` (Android default is enabled).
    /// When `false`, the FM UI is hidden; data is preserved.
    public var isEnabled: Bool {
        get { snapshot().isEnabled }
        set { mutate { $0.isEnabled = newValue } }
    }

    // MARK: - Categories: create / rename / delete / list

    /// All categories in display order (`sortOrder`, then creation date).
    public func listCategories() -> [FavoriteMessageCategory] {
        return snapshot().categories.sorted {
            if $0.sortOrder != $1.sortOrder { return $0.sortOrder < $1.sortOrder }
            return $0.createdAt < $1.createdAt
        }
    }

    public func category(id: String) -> FavoriteMessageCategory? {
        return snapshot().categories.first { $0.id == id }
    }

    /// Creates a category. The name is trimmed; an empty name is rejected
    /// (returns nil). Duplicate names are allowed (Android allows them).
    /// The new category is appended at the end of the order.
    @discardableResult
    public func createCategory(name: String) -> FavoriteMessageCategory? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var created: FavoriteMessageCategory?
        mutate { doc in
            let nextOrder = (doc.categories.map(\.sortOrder).max() ?? -1) + 1
            let category = FavoriteMessageCategory(name: trimmed, sortOrder: nextOrder)
            doc.categories.append(category)
            created = category
        }
        return created
    }

    /// Renames a category. Empty names are rejected; unknown ids are a
    /// no-op returning `false`. The id — and every message tag pointing
    /// at it — is unchanged, so renames never orphan tags.
    @discardableResult
    public func renameCategory(id: String, to newName: String) -> Bool {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        var renamed = false
        mutate { doc in
            guard let index = doc.categories.firstIndex(where: { $0.id == id }) else { return }
            doc.categories[index].name = trimmed
            renamed = true
        }
        return renamed
    }

    /// Deletes a category AND removes it from every message's tag list
    /// (Android `TurboDeleteFMCat`: deleting a category must not leave
    /// dangling tags). Unknown ids are a no-op returning `false`.
    @discardableResult
    public func deleteCategory(id: String) -> Bool {
        var deleted = false
        mutate { doc in
            guard let index = doc.categories.firstIndex(where: { $0.id == id }) else { return }
            doc.categories.remove(at: index)
            // Re-densify sort orders so later appends stay at the end.
            for i in doc.categories.indices {
                doc.categories[i].sortOrder = i
            }
            for key in doc.tags.keys {
                doc.tags[key]?.removeAll { $0 == id }
                if doc.tags[key]?.isEmpty == true {
                    doc.tags.removeValue(forKey: key)
                }
            }
            deleted = true
        }
        return deleted
    }

    /// Moves a category to a new position in the display order.
    @discardableResult
    public func moveCategory(id: String, to newIndex: Int) -> Bool {
        var moved = false
        mutate { doc in
            let ordered = doc.categories.sorted { $0.sortOrder < $1.sortOrder }
            guard let current = ordered.firstIndex(where: { $0.id == id }) else { return }
            var mutable = ordered
            let category = mutable.remove(at: current)
            let clamped = max(0, min(newIndex, mutable.count))
            mutable.insert(category, at: clamped)
            for i in mutable.indices {
                mutable[i].sortOrder = i
            }
            doc.categories = mutable
            moved = true
        }
        return moved
    }

    // MARK: - Per-message category tags

    /// Adds a message to a category (Android `TurboAddToFMCat`).
    /// Idempotent; unknown category ids and no-ops return `false`.
    @discardableResult
    public func addToCategory(_ message: FavoriteMessageRef, categoryId: String) -> Bool {
        var added = false
        mutate { doc in
            guard doc.categories.contains(where: { $0.id == categoryId }) else { return }
            var ids = doc.tags[message.stringKey] ?? []
            guard !ids.contains(categoryId) else { return }
            ids.append(categoryId)
            doc.tags[message.stringKey] = ids
            added = true
        }
        return added
    }

    /// Removes a message from a category (Android `TurboDeleteFromFMCat`).
    /// Removing the last tag deletes the message's tag entry entirely.
    @discardableResult
    public func removeFromCategory(_ message: FavoriteMessageRef, categoryId: String) -> Bool {
        var removed = false
        mutate { doc in
            guard var ids = doc.tags[message.stringKey] else { return }
            guard let index = ids.firstIndex(of: categoryId) else { return }
            ids.remove(at: index)
            if ids.isEmpty {
                doc.tags.removeValue(forKey: message.stringKey)
            } else {
                doc.tags[message.stringKey] = ids
            }
            removed = true
        }
        return removed
    }

    /// Removes a message from ALL categories (e.g. when the user deletes
    /// the message from Saved Messages). A no-op when untagged.
    public func removeMessageFromAllCategories(_ message: FavoriteMessageRef) {
        mutate { doc in
            doc.tags.removeValue(forKey: message.stringKey)
        }
    }

    /// The categories a message belongs to, in display order.
    /// (Required query helper: `categoriesForMessage(_:)`.)
    public func categoriesForMessage(_ message: FavoriteMessageRef) -> [FavoriteMessageCategory] {
        let doc = snapshot()
        guard let ids = doc.tags[message.stringKey] else { return [] }
        // uniquingKeysWith, never uniqueKeysWithValues (deep-04 M2): a
        // document with duplicate category ids (hand-edited backup /
        // corrupted store) must not trap. First occurrence wins, matching
        // the dedupe in decodeDocument/replaceDocument below.
        let byId = Dictionary(doc.categories.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return ids.compactMap { byId[$0] }.sorted { $0.sortOrder < $1.sortOrder }
    }

    /// True when the message is tagged with at least one category.
    public func isMessageCategorised(_ message: FavoriteMessageRef) -> Bool {
        return !(snapshot().tags[message.stringKey]?.isEmpty ?? true)
    }

    // MARK: - Query helpers

    /// All tagged message refs in a category (Android `TurboFMCategories`
    /// per-category list). Order is the order tags were added (insertion
    /// order of the document's tag keys is NOT guaranteed — callers that
    /// need chronological order must sort the resolved messages by date
    /// after resolving refs to `EngineMessage`s).
    public func messagesInCategory(_ categoryId: String) -> [FavoriteMessageRef] {
        let doc = snapshot()
        guard doc.categories.contains(where: { $0.id == categoryId }) else { return [] }
        return doc.tags.compactMap { (key, ids) in
            ids.contains(categoryId) ? FavoriteMessageRef(stringKey: key) : nil
        }
    }

    /// All tagged message refs, across every category (Android
    /// `TurboFMAllMessages` shows every favourited message; a message in
    /// two categories appears once here).
    public func allMessages() -> [FavoriteMessageRef] {
        return snapshot().tags.keys.compactMap { FavoriteMessageRef(stringKey: $0) }
    }

    /// Uncategorised messages (Android `TurboFMNotCatMessages`).
    ///
    /// The store cannot know which Saved Messages exist — it only knows
    /// tags. The caller passes the current Saved Messages refs (from the
    /// chat history / Postbox via TelegramCore) and this returns the
    /// subset with no category tag. Pass the full current list, not a
    /// page: a paged input would wrongly report not-yet-loaded messages
    /// as uncategorised.
    public func uncategorisedMessages(from savedMessages: [FavoriteMessageRef]) -> [FavoriteMessageRef] {
        let doc = snapshot()
        return savedMessages.filter { doc.tags[$0.stringKey]?.isEmpty ?? true }
    }

    /// Number of messages in a category (for the per-category count badge).
    public func countInCategory(_ categoryId: String) -> Int {
        return messagesInCategory(categoryId).count
    }

    /// Drops all FM data for this account (used by "Reset FM" / account
    /// logout cleanup). The file is removed; the store resets to empty.
    public func resetAll() {
        queue.sync {
            document = FavoriteMessagesDocument.empty()
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    /// First occurrence of each category id wins; later duplicates are
    /// dropped (deep-04 M2). Also drops empty ids, which can never be
    /// referenced by a tag legitimately.
    private static func dedupedCategories(_ categories: [FavoriteMessageCategory]) -> [FavoriteMessageCategory] {
        var seen: Set<String> = []
        return categories.filter { !$0.id.isEmpty && seen.insert($0.id).inserted }
    }

    /// Replaces the whole document (backup restore entry point — see
    /// `FavoriteMessagesBackupSchema`). Tags pointing at unknown category
    /// ids are pruned; categories keep their ids.
    public func replaceDocument(_ newDocument: FavoriteMessagesDocument) {
        mutate { doc in
            var clean = newDocument
            clean.categories = Self.dedupedCategories(clean.categories)
            let knownIds = Set(clean.categories.map(\.id))
            for key in clean.tags.keys {
                clean.tags[key]?.removeAll { !knownIds.contains($0) }
                if clean.tags[key]?.isEmpty == true {
                    clean.tags.removeValue(forKey: key)
                }
            }
            doc = clean
        }
    }
}
