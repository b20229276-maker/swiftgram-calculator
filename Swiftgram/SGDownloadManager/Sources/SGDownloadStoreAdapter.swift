import Foundation

/// Host adapter: the seam between `SGDownloadQueue` and the STOCK download
/// storage. The host (app side, in `ChatListSearchListPaneNode` / a small
/// controller — see the patch proposal) implements this protocol by mapping
/// the two stock signals; this module never imports TelegramCore, Postbox,
/// or FetchManagerImpl, so the "no parallel DB" rule is enforced by the
/// module boundary itself.
///
/// Stock mappings the host must implement (all verified in-repo):
/// - `activeDownloads()`: `FetchManagerImpl.entriesSummary` — one
///   `SGDownloadQueueItem` per entry with a `.messageId` location key,
///   state `.paused` when `entry.isPaused`, else `.downloading` (or
///   `.queued` when the host knows the entry has not started; the stock
///   summary does not distinguish — see w14-report.md), `date` = the
///   source message's timestamp, `size` from the resource reference.
///   R5 CORRECTION (2026-12-07): `progress` MUST be filled from the
///   composed stock seam, not left nil: subscribe per entry to
///   `engine.resources.status(resource:)` (`EngineMediaResource
///   .FetchStatus`) exactly as `ChatListController.swift:552-646` does
///   (`.Local` → 1.0, `.Remote` → 0.0, `.Paused(p)` / `.Fetching(_,
///   p)` → `p`). The first draft of this adapter wrongly said no
///   progress seam exists; the seam is the composition, not a field
///   on `FetchManagerEntrySummary`.
///   Entries whose location key is not a message are skipped (the stock
///   pane does the same).
/// - `completedDownloads()`: `recentDownloadItems(postbox:)` — one item per
///   `RenderedRecentDownloadItem`, state `.completed`, `date` = `timestamp`,
///   `size` = `size`. The stock function already filters to locally
///   present resources, so "downloaded" here means "verified local".
/// - `promote`, `setPaused`, `cancel`: `FetchManagerImpl.raisePriority`,
///   `toggleInteractiveFetchPaused`, `cancelInteractiveFetches`,
///   respectively, keyed by resource id. There is NO stock API to reorder
///   the queue arbitrarily or to move an item to an explicit position —
///   `raisePriority` only lifts one entry to the top. Queue "ordering" in
///   this module is therefore *display* ordering (sort by date) plus
///   promote-to-top; anything else needs a new FetchManager seam (see
///   w14-report.md).
/// - `clearCompleted()`: `clearRecentDownloadList(postbox:)` — clears the
///   stock RecentDownloads ordered list. This is the ONLY destructive
///   operation, and it deletes stock data, so the host must confirm with
///   the user first.
public protocol SGDownloadStore: AnyObject {
    /// Current in-progress items, from the fetch manager.
    func activeDownloads() -> [SGDownloadQueueItem]
    /// Current completed items, from the stock RecentDownloads list.
    func completedDownloads() -> [SGDownloadQueueItem]
    /// Lift one in-progress download to the top of the fetch order.
    /// No-op (returning false) when the resource is not in progress.
    @discardableResult func promoteToTop(resourceId: String) -> Bool
    /// Pause / resume one in-progress download.
    @discardableResult func setPaused(_ paused: Bool, resourceId: String) -> Bool
    /// Cancel one in-progress download. Returns false when not in progress.
    @discardableResult func cancel(resourceId: String) -> Bool
    /// Clear the stock completed-downloads list. Destructive; host confirms.
    func clearCompleted()
}

/// In-memory controller over a `SGDownloadStore`. Owns the sort order and
/// filter (persisted under the unified `SGSimpleSettings`
/// `downloadSortOrder`/`downloadListFilter` keys — single source of truth,
/// audit D10-02; read/written as raw key strings so this module stays
/// dependency-free), refreshes snapshots from the store, and
/// exposes the queue the UI renders. It holds no download records of its
/// own beyond the latest snapshot: every refresh re-reads the stock store.
///
/// Threading: the host must call all methods on the main queue (the stock
/// `entriesSummary` / `recentDownloadItems` signals deliver there).
public final class SGDownloadQueueController {
    private enum Key: String {
        case sortOrder = "downloadSortOrder"
        case filter = "downloadListFilter"
    }

    private let store: SGDownloadStore
    private let userDefaults: UserDefaults

    public private(set) var queue: SGDownloadQueue

    public var sortOrder: SGDownloadSortOrder {
        didSet {
            self.userDefaults.set(self.sortOrder.rawValue, forKey: Key.sortOrder.rawValue)
            self.queue = self.queue.withSortOrder(self.sortOrder)
        }
    }

    public var filter: SGDownloadListFilter {
        didSet {
            self.userDefaults.set(self.filter.rawValue, forKey: Key.filter.rawValue)
            self.queue = self.queue.withFilter(self.filter)
        }
    }

    public init(store: SGDownloadStore, userDefaults: UserDefaults = .standard) {
        self.store = store
        self.userDefaults = userDefaults
        self.sortOrder = SGDownloadSortOrder(rawValue: userDefaults.string(forKey: Key.sortOrder.rawValue) ?? "") ?? .dateDescending
        self.filter = SGDownloadListFilter(rawValue: userDefaults.string(forKey: Key.filter.rawValue) ?? "") ?? .all
        self.queue = SGDownloadQueue(sortOrder: self.sortOrder, filter: self.filter)
        self.refresh()
    }

    /// Re-reads both stock snapshots and rebuilds the queue. Call when the
    /// host's stock signals emit (the stock `.downloads` pane already
    /// subscribes to both; hook `refresh()` into that subscription).
    public func refresh() {
        self.queue = SGDownloadQueue.merging(
            inProgress: self.store.activeDownloads(),
            completed: self.store.completedDownloads(),
            sortOrder: self.sortOrder,
            filter: self.filter
        )
    }

    /// Promote one download to the top of the fetch order (the only
    /// reorder operation the stock fetch manager supports), then refresh.
    @discardableResult
    public func promoteToTop(resourceId: String) -> Bool {
        let result = self.store.promoteToTop(resourceId: resourceId)
        if result {
            self.refresh()
        }
        return result
    }

    @discardableResult
    public func setPaused(_ paused: Bool, resourceId: String) -> Bool {
        let result = self.store.setPaused(paused, resourceId: resourceId)
        if result {
            self.refresh()
        }
        return result
    }

    @discardableResult
    public func cancel(resourceId: String) -> Bool {
        let result = self.store.cancel(resourceId: resourceId)
        if result {
            self.refresh()
        }
        return result
    }

    /// Clears the stock completed list via the store, then refreshes.
    /// The host must have confirmed with the user before calling.
    public func clearCompleted() {
        self.store.clearCompleted()
        self.refresh()
    }
}
