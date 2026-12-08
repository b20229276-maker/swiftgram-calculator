# SGSettingsBackup

Local JSON export / import / reset of the mod's settings — one backup hub
for the TurboTel and KRGram hubs, which overlap heavily (inventory §3.4
settings hub, §3.5 K1: build ONE hub, not two).

Android counterparts: `TurboSaveSetting` / `TurboRestoreSetting` /
`TurboResetSetting`, `TurboSettingsSaved`, `TurboSettingsFileName`,
`TurboBackupFiles`, KRGram reset/restore/save-settings rows
(ARSC `0x7f102b27-2d`).

## What is backed up

| Section | Contents | Source |
|---|---|---|
| `settings` | Every `SGSimpleSettings` flag/value listed in `SGSettingsBackupSnapshot.entries` (keyed by `SGSimpleSettings.Keys` raw value) | Typed accessors on export; raw `UserDefaults` writes on import |
| `ghost` | Ghost-mode flags (`ghostModeEnabled`, `ghostSecretlyRead`, `ghostHideOnlineStatus`, `ghostHideTyping`) | Typed `SGSimpleSettings` properties, read on export; raw writes on import |
| `favoriteMessages` | Worker 13's `FavoriteMessagesBackupSchema.Backup`: `sgFavoriteMessagesBackupVersion`, `accountId`, `categories[]` (id/name/createdAt/sortOrder), `tags[]` (peerId/messageId/categoryIds), `isEnabled` | `SGFavoriteMessagesBackupAdapter` wrapping the per-account `FavoriteMessagesStore` |
| `dialogCategories` | Category id / title / peer ids | `UserDefaults` key `sgDialogCategories` — see contract below |

## What is NEVER backed up, imported or reset

Hidden-chat IDs (`sgHiddenChats.<accountId>`, `HiddenChatStore`),
hidden-account IDs (`sgHiddenAccountIds`, `SGHiddenAccounts`),
passcodes / pattern hashes (the hidden-chat passcode Keychain record)
and lock state are **excluded by default and by design**: they are
passcode-gated, owned by the hidden-chats worker. This module never
writes, deletes or exports any of them; since audit 14 C1/C2 it READS
the hidden sets for one purpose only — filtering identifier-bearing
sections so they cannot leak: `lastAccountFolders` and
`outgoingLanguageTranslation` (dictionary keys embed account/peer ids)
are excluded from export entirely, favourite-message tags and dialog
categories have hidden peers stripped (all peer references are
stripped while the hidden-chats passcode session is locked, when the
hidden set cannot be determined), and a favourite-messages section
belonging to a hidden account is omitted whole. A backup file handed
to someone else therefore leaks no hidden-chat membership, and a restore
can never unhide anything. There is no opt-in to include them in v1; if
one is ever wanted it must be built behind the hidden-chats passcode by
that worker, not here.

Also excluded: `primaryUserId` (account identity), `regDateCache`
(binary per-peer data), `status` / `ephemeralStatus` (session state),
`translatorLogsExpiration` (transient 24 h debug flag). `bottomTabStyle`
is exported (it always reads `.ios`) but ignored on import — its setter
is a no-op.

## Format

`SGSettingsBackupDocument`: `format = "swiftgram-settings-backup"`,
`formatVersion = 1`, `app = "swiftgram-ios"`, unix-seconds `exportedAt`,
`settings` / `ghost` / `favoriteMessages` / `dialogCategories`.
JSON is pretty-printed with sorted keys (deterministic, diffable).
Dates are unix seconds (`.secondsSince1970`), matching Worker 13's
`FavoriteMessagesStore` — the one date-carrying section
(`favoriteMessages.categories[].createdAt`) must encode exactly as
Worker 13's own files do.
See `SGSettingsBackupFormat.swift` for the full schema.

Import validation: wrong `format` / `app` or a `formatVersion != 1` is
rejected whole with a clear error; malformed JSON is rejected; a file
over 5 MB is rejected; unknown settings keys are ignored and counted;
a wrongly-typed value for a known key is skipped and counted; an invalid
category is dropped with a warning; a favourite-messages section newer
than this build understands is dropped with a warning. Import never
crashes and never applies garbage. Percentage settings
(`accountColorsSaturation`, `outgoingPhotoQuality`) are clamped to
0…100 with a warning.

Semantics: **settings merge** (only keys present in the file are written),
**categories replace** (a category list in the file replaces the stored
list wholesale, including an empty list — but only when the section is
present: `dialogCategories` is optional in the document, so a file
omitting the section leaves stored categories alone. R4 fix, 2026-12-07:
it was non-optional, so an omitted key decoded to `[]` and a restore
wiped categories. The same R4 pass closed an envelope hole: the
synthesized `Codable` init defaults missing `format`/`formatVersion`/
`app` keys, so a bare `{}` used to pass the envelope checks; the codec
now requires those keys to be present.) Favourite messages also
**replace**, via `FavoriteMessagesStore.replaceDocument(_:)` (tags
pointing at unknown categories are pruned by the store); Worker 13's
merge-by-id variant remains possible later using the same primitives,
but a restore that merged would silently resurrect categories the user
deleted before exporting. A favourite-messages section is **refused
when its `accountId` differs** from the current account (Worker 13's
recommendation) and reported as a skipped section.

## Restart

Import and reset write raw `UserDefaults` values because the typed
`@UserDefault` wrapper caches values with no invalidation API. The
restored values therefore take effect after a restart — the same
behaviour most toggles in `SGSettingsController` already have
(`askForRestart`). The screen offers "Restart Now" (`exit(0)`, the same
call `SGSettingsController` uses) or "Later".

## Cross-worker contracts

- **Ghost worker (landed):** flags are the typed `SGSimpleSettings`
  properties `ghostModeEnabled` / `ghostSecretlyRead` /
  `ghostHideOnlineStatus` / `ghostHideTyping` (standard suite, global
  not per-account). This module reads them typed and writes the same
  keys raw. Sub-toggles keep their stored value while the master is
  off; the backup preserves all four independently, so a restore
  reproduces the same effective (master && sub) state.
- **Worker 13 (favourite messages, landed):** the section shape is
  Worker 13's `FavoriteMessagesBackupSchema.Backup` — that file names
  this module as the owner of the backup file and merge policy, and
  this module embeds its `Backup` struct verbatim (single source of
  truth, no mirrored schema). Register the adapter where the
  per-account store is created:
  `SGSettingsBackupProviders.favoriteMessageCategoriesProvider =
  SGFavoriteMessagesBackupAdapter(accountId:store:)`. Until it
  registers, the section is omitted on export and reported as skipped
  on import. Message identity is `(peerId: Int64, messageId: Int32)` —
  a bare message id is not unique across chats.
- **Dialog-categories worker (not landed yet):** store categories as
  JSON `Data` of `[SGDialogCategory]` in `UserDefaults.standard` under
  `sgDialogCategories`, or update `SGSettingsBackupSnapshot` to read its
  store. Stock Telegram folders are server-side and are NOT part of
  this backup.
- **Worker 3 (settings screen):** this module must NOT be edited into
  `SGSettingsController.swift` by this worker. The entry row lives in
  patch proposal `analysis/patches/w12-sgsettingscontroller-backup-entry.patch`.

## Files

- `Sources/SGSettingsBackupFormat.swift` — document, value enum, errors.
- `Sources/SGSettingsBackupCodec.swift` — encode / decode / validate.
- `Sources/SGSettingsBackupSnapshot.swift` — settings table, snapshot,
  apply, reset, provider protocol + registry.
- `Sources/SGFavoriteMessagesBackupAdapter.swift` — Worker 13 adapter.
- `Sources/SGSettingsBackupStore.swift` — share sheet / file picker,
  temp file, last-saved/restored dates.
- `Sources/SGSettingsBackupController.swift` — the screen (plain
  `UITableViewController`, no `SGItemListUI` / `AccountContext` dep).
- `Sources/SGSettingsBackupStrings.swift` — English strings + proposed
  `SGLocalizable.strings` keys.

## What needs Mac/Xcode verification

- `Make.py build` (this Linux VM has no Xcode/Swift toolchain).
- The `SGSettingsUI` patch: entry row pushes this controller; check the
  push works from the Swiftgram settings screen on device/simulator.
- Whether `SGSettingsBackup` must be added to the `TelegramUIFramework`
  export lists (`Telegram/CLAUDE.md` — new app libraries in release
  builds) — `SGSettingsUI` already links into `TelegramUI`, so most
  likely only the `SGSettingsUI/BUILD` dep in the patch is needed, but
  confirm on the release configuration.
- Share sheet on iPad (popover anchor) and the file picker with a
  backup file from Files / iCloud Drive (read-only access via the
  picker is fine; the app never writes to iCloud itself).
- End-to-end: export on account A, import on account A (restores),
  import on account B (FM section refused, settings still restore),
  import of a hand-corrupted file (clean error, no crash, nothing
  applied), Reset (settings defaulted, hidden chats untouched).
