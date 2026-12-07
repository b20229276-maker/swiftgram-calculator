# SGDownloadManager — download-queue enhancement (no parallel DB)

Enhances the STOCK downloads UI; it does not create a download database.

## The no-parallel-DB decision

Android TurboTel keeps its own SQLite table `turbo_idm(mid, uid, date,
data)` and a `DownloadReceiver`. On iOS that table would duplicate two
stock stores that already exist and already stay in sync with the sync
layer:

- in-progress: `FetchManagerImpl.entriesSummary`
- completed: Postbox `OrderedItemList` `RecentDownloads`
  (`recentDownloadItems(postbox:)`, capped at 200, filtered to
  locally-present resources via `MediaBox.resourceStatus`)

A third store would drift from both (a file deleted from MediaBox would
still be "downloaded" in our table; a finished fetch would need a manual
copy into our table). So this module stores nothing: `SGDownloadStore`
is a protocol the host implements by mapping the two stock signals, and
`SGDownloadQueueController` keeps only the latest snapshot plus the
sort/filter choice.

## Files

- `Sources/SGDownloadQueueModel.swift` — `SGDownloadState`,
  `SGDownloadQueueItem`, `SGDownloadSortOrder` (Android `ORDER BY date
  ASC/DESC`), `SGDownloadListFilter` (Android Downloaded / Not Downloaded /
  All), `SGDownloadQueue` (in-progress + completed sections).
- `Sources/SGDownloadStoreAdapter.swift` — `SGDownloadStore` protocol
  (host maps the stock signals) + `SGDownloadQueueController`.

## Rules

- No TelegramCore / Postbox / FetchManagerImpl import in this module.
  The dependency direction is host -> module, never module -> stock.
- Queue "ordering" is display sort (by date) + promote-to-top only.
  Stock `FetchManagerImpl` exposes `raisePriority` (top only) — there is
  no move-to-position API. Do not fake one by cancelling and re-adding
  fetches; that would restart downloads.
- `clearCompleted()` deletes stock data (`clearRecentDownloadList`); the
  host must confirm with the user first.

## Verification (needs Mac/Xcode — NOT done on this Linux VM)

- Implement the `SGDownloadStore` adapter in the `.downloads` pane
  (`ChatListSearchListPaneNode`, see patch proposal), build with Make.py,
  and check on a simulator: in-progress items appear with pause/cancel,
  completed items appear sorted both ways, the filter hides each section,
  promote-to-top actually reorders the fetch.
