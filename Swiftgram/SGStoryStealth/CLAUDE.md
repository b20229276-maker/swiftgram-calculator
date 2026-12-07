# SGStoryStealth

Story stealth alignment with the Ghost panel (Android spec §3.1 G5 + G6).
Reuse, do not rebuild: the permanent stealth implementation already exists
and this module only adds (a) one combined gate check and (b) a local
25-minute "Hide Next Views" timer. It edits no TelegramCore/TelegramUI or
settings file; wiring is via patch proposals in
`~/workspace/swiftgram/analysis/patches/w7-*.patch.txt`.

## Files

- `Sources/SGStoryStealthGate.swift` — `SGStoryStealthGate`:
  `isPermanentStealthActive`, `isStoryStealthActive` (live + pure form),
  `isGhostPanelStoryStealthOn`, `shouldSuppressStoryViewReport`.
- `Sources/SGStoryStealthTimer.swift` — `SGStoryStealthTimer`: local
  25-minute window (`startHideNextViews` / `cancelHideNextViews` /
  `hideNextViewsRemaining` / `isHideNextViewsActive`), one `UserDefaults`
  timestamp under `sg.storyStealth.hideNextViewsUntilTimestamp`.
- `BUILD` — `swift_library`, dep `//Swiftgram/SGSimpleSettings:SGSimpleSettings` only.

## The existing implementation (verified, not rebuilt)

- Settings: `storyStealthMode` (default `false`) + `canUseStealthMode`
  (default `true`) in `SGSimpleSettings` (`SimpleSettings.swift:112-113`,
  `275-276`, `413-417`); `isStealthModeEnabled = storyStealthMode &&
  canUseStealthMode` (`:677`). (R3: line corrected from 648-650.)
- UI: toggle in Stories section iff `canUseStealthMode`
  (`SGSettingsController.swift:214-215`); Worker 3 already shows the same
  toggle in the Ghost Mode section (`:244-251`).
- Enforcement (the choke point): `TelegramEngineMessages.markStoryAsSeen`
  (`TelegramCore/.../TelegramEngineMessages.swift:1809-1816`) returns
  `.never()` when `isStealthModeEnabled`, so `_internal_markStoryAsSeen`
  never runs and no `stories.readStories` / `stories.incrementStoryViews`
  is ever sent. All four UI call sites (`StoryChatContent.swift:1134`,
  `1436`, `1834` pinned, `3098`) go through that wrapper. The only
  `stories.readStories` sender is `pushStoriesAreSeen` in
  `submodules/TelegramCore/Sources/State/ManagedSynchronizeViewStoriesOperations.swift:125`,
  fed only by the `SynchronizeViewStories` op enqueued in `_internal_markStoryAsSeen`
  (`Stories.swift:2142`). (R3: path corrected — it is under `State/`, not
  `TelegramEngine/Messages/`; a second same-named `pushStoriesAreSeen` in
  `State/ManagedSynchronizePeerStoriesOperations.swift:117` only polls peer
  stories and sends no `readStories`.) Verdict: the gate suppresses reporting
  end to end — with the caveats in `w7-report.md` §2 (local `maxReadId`
  is also not advanced, so stories stay locally unread; the gate is
  wrapper-level only; ops already queued before stealth was enabled still
  flush).

## The Premium gate — the honest finding

- `canUseStealthMode` is set from **Swiftgram's own server**, not from
  Telegram Premium: `SGAPIWebSettings/Sources/File.swift:16`,
  `canUseStealthMode = webSettings.global.storiesAvailable`. What grants
  `storiesAvailable` server-side is not determinable from this repo.
  Scheme default is `storiesAvailable: false`.
- Stock Telegram stealth **is** Premium: "View Anonymously" is offered
  only when `isPremium` (`submodules/ChatListUI/Sources/ChatListController.swift:3579-3589`,
  `StoryItemSetContainerComponent.swift:6860`), and
  `stories.activateStealthMode` is Premium-only server-side. (R3: paths/lines corrected.)
- The permanent client-side gate never calls `activateStealthMode`, so it
  needs no Premium *as implemented* — but its availability is still
  server-gated through `canUseStealthMode`. **No bypass is proposed
  anywhere in this module or its patches.** G5 "free for all ghost users"
  is therefore NOT established; see `w7-report.md` §1.
- The 25-minute timer is local-only suppression (same mechanism as the
  permanent gate, time-boxed). It never calls `activateStealthMode`, so
  it needs no Premium and no `canUseStealthMode` — but it also cannot
  hide views retroactively (server stealth hides the past 5 min) and
  cannot hide views from other devices. That trade-off is a product
  decision for the parent/user; it is flagged in `w7-report.md` §3.

## Dependencies

- `SGSimpleSettings.shared.ghostModeEnabled` + `.ghostSecretlyRead` etc.
  (Worker 1, landed) and `storyStealthMode` / `canUseStealthMode` /
  `isStealthModeEnabled` (pre-existing). No TelegramCore import: this
  module holds policy + timer state only; the engine call site stays in
  TelegramCore and reads the gate.
- Wiring the module in: add `"//Swiftgram/SGStoryStealth:SGStoryStealth"`
  to the `deps` of `//submodules/TelegramCore:TelegramCore` (P0 patch),
  `//submodules/TelegramUI/Components/Stories/StoryContainerScreen`
  (P1 badge patch), and `//Swiftgram/SGSettingsUI:SGSettingsUI` (P1,
  only if Worker 3's row implementation imports the timer directly).

## Verification (needs Mac/Xcode — not done here)

- `Make.py build` with the P0 patch applied; the module must compile
  under `-warnings-as-errors`.
- Behaviour (proxy / server log): with permanent stealth on, open a
  story and confirm no `stories.readStories` and no
  `stories.incrementStoryViews` (pinned story) is issued; same with
  Ghost Mode on + timer running and permanent stealth off; after the
  timer expires, confirm the next view IS reported. Confirm the story
  stays locally unread (ring persists) while suppressed — by design.
- Confirm the timer row never triggers `stories.activateStealthMode`
  (non-Premium account must not see a Premium error / upgrade prompt
  from starting "Hide Next Views").
