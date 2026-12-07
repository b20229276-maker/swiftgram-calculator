import Foundation

/// Download-queue model — the iOS port of TurboTel's Download Manager (IDM),
/// re-implemented as an enhancement of the STOCK downloads, NOT a parallel DB.
///
/// Android evidence (APK_FEATURE_INVENTORY.md §3.4):
/// - SQL `CREATE TABLE turbo_idm(mid INTEGER PRIMARY KEY, uid INTEGER, date
///   INTEGER, data BLOB)`, `SELECT * FROM turbo_idm ORDER BY date ASC/DESC`,
///   `DELETE FROM turbo_idm WHERE mid = %d`
/// - ARSC `0x7f100e38` 'Download Manager', `TurboDownloadedMedia`,
///   `TurboNotDownloadedMedia`, `TurboAllMedia`
/// - `Lturbotel/Utils/DownloadReceiver;`
///
/// iOS stock equivalents (verified in-repo, see w14-report.md §2):
/// - Completed downloads: `recentDownloadItems(postbox:)` in
///   `submodules/TelegramCore/Sources/SyncCore/SyncCore_RecentDownloadItem.swift`
///   — a Postbox `OrderedItemList` (`Namespaces.OrderedItemList.RecentDownloads`,
///   capped at 200, most-recent-first), rendered as `RenderedRecentDownloadItem`
///   and already filtered to resources whose `MediaBox` status is `.Local`.
/// - In-progress downloads: `FetchManagerImpl.entriesSummary`
///   (`FetchManagerEntrySummary`: resource reference, `FetchManagerPriorityKey`,
///   `isPaused`), with host controls `raisePriority(resourceId:)`,
///   `toggleInteractiveFetchPaused(resourceId:isPaused:)`,
///   `cancelInteractiveFetches(resourceId:)`.
/// - Downloads UI: the `.downloads` pane of
///   `submodules/ChatListUI/Sources/ChatListSearchListPaneNode.swift` (~line 2026),
///   which already combines in-progress items and done items.
///
/// This module therefore stores NOTHING itself: no SQLite table, no
/// `turbo_idm` equivalent, no file. It is a pure transformation over the two
/// stock signals above (supplied by the host through `SGDownloadStore`),
/// plus the sort / section / state logic the stock UI lacks. If the stock
/// signals disappear, this module shows an empty list — it never invents
/// download records.
public enum SGDownloadState: String, Codable, Equatable, CaseIterable {
    /// Queued but not started (in the fetch manager's entries, not active).
    case queued
    /// Actively fetching.
    case downloading
    /// User-paused via the fetch manager (`isPaused == true`).
    case paused
    /// Fully present locally (`MediaBox` status `.Local`).
    case completed
    /// Fetch failed / resource no longer available.
    case failed
    /// Cancelled by the user (removed from the fetch manager).
    case cancelled
}

/// One download, as the queue UI sees it. `resourceId` is the stock
/// `MediaResourceId` string; `messageId` identifies the source message
/// (peer + id + namespace are carried by the host's stock record — this
/// struct keeps the host-opaque `sourceMessageKey` so the queue never has
/// to import Postbox types).
public struct SGDownloadQueueItem: Equatable, Hashable {
    public var resourceId: String
    /// Host-opaque key of the source message (e.g. `"peerId:id:namespace"`).
    /// Used for identity and for opening the message; never parsed here.
    public var sourceMessageKey: String
    /// Unix time of the download (stock `RecentDownloadItem.timestamp` for
    /// completed items; message timestamp for in-progress ones). This is
    /// the `date` column Android sorted on (`ORDER BY date ASC/DESC`).
    public var date: Int32
    /// Total size in bytes when known (stock `RenderedRecentDownloadItem.size`).
    public var size: Int64?
    /// Fraction 0...1 when the host can report progress; nil = unknown.
    /// R5 CORRECTION (2026-12-07): the first draft claimed no stock
    /// progress seam exists. That is wrong. `FetchManagerEntrySummary`
    /// itself carries no fraction, but stock composes one per entry in
    /// `ChatListController.swift:552-646`: for each entry it subscribes
    /// to `engine.resources.status(resource:)` (`EngineMediaResource
    /// .FetchStatus`) and maps `.Local` → 1.0, `.Remote` → 0.0,
    /// `.Paused(progress)` / `.Fetching(_, progress)` → that progress
    /// (`MediaResourceStatus`: `.Fetching(isActive:progress)`,
    /// `.Paused(progress)`). The host adapter must do the same
    /// composition (see `SGDownloadStoreAdapter`) instead of leaving
    /// progress nil. `nil` remains valid only for an entry whose
    /// status signal has not emitted yet.
    public var progress: Double?
    public var state: SGDownloadState

    public init(resourceId: String, sourceMessageKey: String, date: Int32, size: Int64? = nil, progress: Double? = nil, state: SGDownloadState) {
        self.resourceId = resourceId
        self.sourceMessageKey = sourceMessageKey
        self.date = date
        self.size = size
        self.progress = progress
        self.state = state
    }

    public var isDownloaded: Bool {
        return self.state == .completed
    }
}

/// Android's `ORDER BY date ASC/DESC` on `turbo_idm`, as a setting.
public enum SGDownloadSortOrder: String, Codable, Equatable, CaseIterable {
    /// Newest first (stock `recentDownloadItems` order; default).
    case dateDescending
    /// Oldest first (Android `ORDER BY date ASC`).
    case dateAscending

    public func sort(_ items: [SGDownloadQueueItem]) -> [SGDownloadQueueItem] {
        switch self {
        case .dateDescending:
            return items.sorted { $0.date > $1.date }
        case .dateAscending:
            return items.sorted { $0.date < $1.date }
        }
    }
}

/// Android's `TurboDownloadedMedia` / `TurboNotDownloadedMedia` /
/// `TurboAllMedia` filter, as a setting.
public enum SGDownloadListFilter: String, Codable, Equatable, CaseIterable {
    /// Both sections (Android `TurboAllMedia`).
    case all
    /// Only locally-present items (Android `TurboDownloadedMedia`).
    case downloadedOnly
    /// Only items not yet local (Android `TurboNotDownloadedMedia`).
    case notDownloadedOnly
}

/// The queue view-model: two stock-backed sections, sorted and filtered.
///
/// Invariants:
/// - `inProgress` holds queued/downloading/paused items (from the fetch
///   manager's `entriesSummary`); `completed` holds `.completed` items
///   (from `recentDownloadItems`). An item is never in both.
/// - Sorting is applied within each section by `sortOrder`; the filter
///   hides whole sections, it never moves an item between them.
/// - The 200-item cap of the stock RecentDownloads list is inherited, not
///   worked around: completed history beyond 200 is not shown, and this
///   module must not extend the cap by keeping its own copy.
public struct SGDownloadQueue: Equatable {
    public var inProgress: [SGDownloadQueueItem]
    public var completed: [SGDownloadQueueItem]
    public var sortOrder: SGDownloadSortOrder
    public var filter: SGDownloadListFilter

    public init(
        inProgress: [SGDownloadQueueItem] = [],
        completed: [SGDownloadQueueItem] = [],
        sortOrder: SGDownloadSortOrder = .dateDescending,
        filter: SGDownloadListFilter = .all
    ) {
        self.inProgress = sortOrder.sort(inProgress)
        self.completed = sortOrder.sort(completed)
        self.sortOrder = sortOrder
        self.filter = filter
    }

    /// Items visible under the current filter, in-progress first (matching
    /// the stock `.downloads` pane, which lists in-progress items above
    /// done items).
    public var visibleItems: [SGDownloadQueueItem] {
        switch self.filter {
        case .all:
            return self.inProgress + self.completed
        case .downloadedOnly:
            return self.completed
        case .notDownloadedOnly:
            return self.inProgress
        }
    }

    public var inProgressCount: Int { self.inProgress.count }
    public var completedCount: Int { self.completed.count }
    public var totalCount: Int { self.inProgressCount + self.completedCount }

    /// Re-sorts both sections under a new order. Pure; returns a new value.
    public func withSortOrder(_ order: SGDownloadSortOrder) -> SGDownloadQueue {
        return SGDownloadQueue(inProgress: self.inProgress, completed: self.completed, sortOrder: order, filter: self.filter)
    }

    /// Re-filters. Pure; returns a new value.
    public func withFilter(_ filter: SGDownloadListFilter) -> SGDownloadQueue {
        return SGDownloadQueue(inProgress: self.inProgress, completed: self.completed, sortOrder: self.sortOrder, filter: filter)
    }

    /// Merges fresh stock snapshots into a new queue value. Items are
    /// keyed by `resourceId`; an in-progress item that appears in the
    /// completed snapshot (download finished between snapshots) moves
    /// sections. Items absent from both snapshots drop out (cancelled, or
    /// pruned from the stock 200-item list).
    public static func merging(
        inProgress: [SGDownloadQueueItem],
        completed: [SGDownloadQueueItem],
        sortOrder: SGDownloadSortOrder,
        filter: SGDownloadListFilter
    ) -> SGDownloadQueue {
        let completedIds = Set(completed.map { $0.resourceId })
        let stillInProgress = inProgress.filter { !completedIds.contains($0.resourceId) }
        return SGDownloadQueue(inProgress: stillInProgress, completed: completed, sortOrder: sortOrder, filter: filter)
    }
}
