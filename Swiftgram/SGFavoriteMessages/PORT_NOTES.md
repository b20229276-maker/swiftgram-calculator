# SGFavoriteMessages — port notes

Android spec: `APK_FEATURE_INVENTORY.md` §3.4, "Favourite messages (FM)":
`TurboFavoriteMessage`, `TurboAddFavoriteMessageCat`, `TurboAddToFMCat`,
`TurboDeleteFromFMCat`, `TurboEditFMCatName`, `TurboFMCategories`,
`TurboFMAllMessages`, `TurboFMNotCatMessages`, `TurboFMNoFM`,
`Enable Favorite Messages` (ARSC `0x7f100f16`), `Favorite messages`
(ARSC `0x7f102510`).

## What this module is

A local-only store for categorised Saved Messages. One
`FavoriteMessagesStore` per account, backed by a versioned JSON document
(`FavoriteMessagesDocument`) in
`Application Support/Swiftgram/sg-favorite-messages-<accountId>.json`.
No Postbox import, no TelegramCore import (repo refactor rules), no
network, no sync — FM data is local mod metadata and must never reach
the server.

## Files

- `FavoriteMessageCategory.swift` — `FavoriteMessageRef` (peerId +
  messageId), `FavoriteMessageCategory` (UUID id, name, sortOrder),
  `FavoriteMessagesDocument` (isEnabled + categories + tags).
- `FavoriteMessagesStore.swift` — the store: master toggle,
  create/rename/delete/move/list categories, add/remove tags, and the
  query helpers `messagesInCategory(_:)`, `uncategorisedMessages(from:)`,
  `categoriesForMessage(_:)`, `allMessages()`.
- `FavoriteMessagesBackupSchema.swift` — the backup JSON contract shared
  with Worker 12 (category id, name, message ids). Worker 12 owns the
  backup file and the restore policy (REPLACE, decided 2026-12-07);
  this file is the agreed shape.
- `FavoriteMessagesStrings.swift` — English strings as constants until
  integration moves them into `PresentationStrings`.
- `FavoriteMessagesStores.swift` — per-account registry
  (`FavoriteMessagesStores.store(forAccountId:)`): exactly one live
  store per account, so the context menu, FM screen and backup exporter
  never hold divergent in-memory documents. Added 2026-12-07 to replace
  the never-created `sharedContext.favoriteMessagesStore` property the
  original w13 patches assumed (see `FIX_FAVORITE_MESSAGES.md`).

## Integration (not done here — needs Mac/Xcode, see w13-report.md)

1. Add `//Swiftgram/SGFavoriteMessages:SGFavoriteMessages` to the deps
   of the target that hosts the FM screen and the context-menu code.
   PENDING (2026-12-07): the dep belongs in `submodules/TelegramUI/BUILD`
   (`sgdeps`, for `ChatController.swift`) and in
   `submodules/TelegramUI/Components/PeerInfo/PeerInfoScreen/BUILD`
   (`sgdeps`, for `PeerInfoScreen.swift`); both files were last modified
   2026-12-07 18:14–18:16 UTC inside the w8–w10 coordinator's window, so
   the dep lines were NOT added here — add exactly one line to each
   `sgdeps` list (see `FIX_FAVORITE_MESSAGES.md`).
2. Get the store from the registry at each call site — no shared-context
   property, no instantiation at the call site:
   `FavoriteMessagesStores.store(forAccountId: context.account.id.int64)`.
   The original plan ("keep it on the shared account context, next to
   the other SG stores") was superseded 2026-12-07: no SG store is
   exposed on the shared context, and `SharedAccountContext.swift` is
   owned by the w8–w10 coordinator. The w13 patch proposals in
   `analysis/patches/w13-*.patch.txt` were updated to the registry
   accessor the same day.
3. Apply the patch proposals in `analysis/patches/w13-*.patch.txt`:
   context-menu actions, Saved Messages entry point, FM screen.
4. Move `FavoriteMessagesStrings` into `PresentationStrings`.

## Deliberate limits

- The store returns message *references*, never contents. The UI
  resolves refs via TelegramCore and skips refs whose message is gone
  (deleted / never synced). `uncategorisedMessages(from:)` needs the
  caller to supply the full current Saved Messages list.
- Tag order is insertion order of the JSON dictionary, not chronological;
  callers sort resolved messages by date for display.
- No search, no per-category colour/icon (Android has none either),
  no server sync (Android FM is local-only too).
