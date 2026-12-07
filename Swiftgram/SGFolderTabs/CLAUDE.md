# SGFolderTabs — folder tabs over the stock folders

Model + settings + layout math for TurboTel-style folder tabs. **Not a
folder replacement**: stock iOS folders (`ChatListFilter`, `ChatListFilterTabContainerNode`)
stay the source of truth; this module only orders/selects/presents them.

## Files

- `Sources/SGFolderTabSettings.swift` — settings struct + `UserDefaults`
  store (`sg.folderTabs.*`). Mirrors Android ARSC 0x7f10292e (Tabs Settings).
- `Sources/SGFolderTabModel.swift` — `SGFolderTab`, `SGFolderTabList.build`
  (sort / merge-groups / custom order / swipe navigation), and
  `SGTabVisibilityController` (hide-on-scroll state machine).
- `Sources/SGFolderTabBarLayout.swift` — pure tab-width / reveal-offset math.

## Rules

- No TelegramCore / TelegramUI dependency (Foundation only) so the model
  stays testable without the app. The host maps stock `ChatListFilter`
  values to `SGFolderTab` (see patch proposal
  `analysis/patches/w14-chatlistcontroller-tabs.patch.txt`).
- Never persist a folder list here. Folders live in Postbox / sync; this
  module only persists *presentation* settings.
- The virtual Unread tab (`Kind.unread`) must not be offered until the host
  can back it — stock `ChatListFilter` has no unread-only case, but an
  unread-only folder IS definable in stock terms (`categories == .all` +
  `excludeRead == true`, classified `.unread` by stock's own
  `chatListFilterType`; see w14-report.md R5 corrections). The host must
  wire that folder, not invent a new filter kind.
- Do NOT add settings properties to `SGSimpleSettings` from here; Worker 3
  owns that file (proposal in `w14-settings-proposal-for-w3.patch.txt`).

## Verification (needs Mac/Xcode — NOT done on this Linux VM)

- Wire the patch proposal into `ChatListController`, build with Make.py,
  and check on a simulator: tab order, swipe change, hide-on-scroll,
  bottom placement, merge-groups fallback when the selected tab merges away.
