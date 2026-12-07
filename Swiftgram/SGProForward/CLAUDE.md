# SGProForward

Pro Forward, chat-list tools and in-app toast/banner helpers for Swiftgram.

Spec: `~/workspace/swiftgram/analysis/APK_FEATURE_INVENTORY.md` §3.4
(Pro Forward / forwarding, Chat-list / dialog tools, Toast notifications).
Worker 15 report: `~/workspace/swiftgram/analysis/patches/w15-report.md`.

## What this module is

Engine-agnostic, dependency-free (Foundation only) helpers:

- `SGProForwardSettings.swift` — persisted Pro Forward + toast/banner
  settings (own `UserDefaults` keys, `sg.proForward.*` / `sg.toastBanner.*`).
  Worker 3 owns `SimpleSettings.swift`; the matching keys to add there are
  proposed in `analysis/patches/w15-SimpleSettings.patch.txt` — do NOT
  duplicate the keys here and there. This store is the module-local
  persistence until Worker 3 lands the shared keys.
- `SGProForwardPlanner.swift` — the one-tap Pro Forward plan, the
  hide-sender eligibility rules, the direct-forward confirm step, and the
  Copy Sender Name text builder.
- `SGChatListTools.swift` — mute/unmute requests, unread-only filter spec,
  unread dialog/message counts (incl. count-only-unmuted), and the
  go-to-profile / go-to-message / user-media / user-messages request types.
- `SGToastBanner.swift` — the in-app banner model (position, margin,
  padding, text size, type), pure layout math, and the mapping onto stock
  `UndoOverlayController` (`.info` / `.succeed`, position top/bottom).
- `SGProForwardStrings.swift` — English fallback strings for the new
  actions. Localised strings go through `PresentationStrings` / `SGStrings`
  at the wiring sites; these constants are the fallback only.

## What this module is NOT

- It is not a bypass of Telegram's forward rules. Stock iOS already
  offers "Hide sender name" on forward
  (`ForwardOptionsMessageAttribute(hideNames:)`,
  `ChatMessageActionOptions.swift`, `ChatControllerForwardMessages.swift`).
  Pro Forward is a one-tap action built on that same attribute, and
  `SGProForwardPlanner` reproduces stock's own eligibility gates
  (rich-text messages need Premium to hide names; dice/widget, paid and
  secret-chat messages can never hide names). See `SGProForwardPlanner`.
- It does not touch `TelegramCore` / `TelegramUI` directly. Every helper
  takes plain values (ids as `Int64`/`Int32`, booleans) and the patch
  proposals in `analysis/patches/w15-*.patch.txt` show the exact engine
  calls (`togglePeerMuted`, `updatePeerMuteSetting`,
  `EngineTotalReadCounters`, `navigateToChatController`,
  `makePeerInfoController`, `makePeerSharedMediaController`,
  `UndoOverlayController`) at the call sites.
- It does not port ads gating or any premium unlock. The Premium gate for
  hiding rich-text sender names is respected, never circumvented.

## Rules for editing here

- Keep the module dependency-free. If a helper needs a Telegram type,
  define a small engine-agnostic struct here and map it in the patch.
- Keep the eligibility rules in sync with
  `submodules/TelegramUI/Sources/Chat/ChatMessageActionOptions.swift`
  (`canHideNames` / `hideNamesEnabled`). If stock changes, update
  `SGProForwardPlanner` and the report in the same change.
- No `self.frame = …` inside reusable views (repo rule, `CLAUDE.md`).
  The banner layout in `SGToastBanner.swift` returns a rect; the caller
  positions the view.
