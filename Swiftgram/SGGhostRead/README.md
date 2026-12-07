# SGGhostRead — Ghost Mode "Secretly Read Messages" gate (Android G2)

Single decision point for whether the client may send a read receipt.
See `Sources/GhostReadGate.swift` — the whole module is that one file plus
this README.

## What it gates

Android TurboTel/KRGram G2 (inventory §3.1, ARSC `0x7f1011c4`/`0x7f1011c5`):
"Secretly Read Messages — Read others' messages without sending read tick
(like conversation preview)". On iOS the "read tick" is:

- `messages.readHistory` / `channels.readHistory` /
  `messages.readEncryptedHistory` (pushed from a locally advanced read
  state by `SynchronizePeerReadState`),
- `messages.readDiscussion` / `messages.readSavedHistory` (forum-thread reads),
- `messages.readMessageContents` / `channels.readMessageContents`
  (per-message content-consumed tick: mentions, reactions/poll votes, live
  locations, view-once content).

All of them funnel through the interactive-read path
(`_internal_applyMaxReadIndexInteractively` and friends) or through the
pending-consume queues. The patch proposals in
`~/workspace/swiftgram/analysis/patches/w4-*.patch.txt` apply
`GhostReadGate` at each of those sites. No other module should re-derive the
flag: call `GhostReadGate.shouldSendReadReceipt()` /
`.shouldMarkRead()` / `.shouldSendMessageContentsRead()` /
`.shouldPushReadState()`.

## Deliberate side effect — messages stay unread server-side

While Ghost Mode + Secretly Read are on, nothing in this module advances a
read state or queues one. Consequences, all by design:

- **Unread badges do not clear.** The chat list, folder counts and the app
  badge keep showing the chats as unread, because the server still counts
  them unread and the local read state is never advanced. Opening a chat
  reads it on screen only.
- **The unread state is not lost, it is deferred.** Nothing is dropped: no
  read is ever queued while the gate is closed, so there is nothing to
  "replay" later. The moment the user turns Secretly Read off, the next
  chat open (or the next explicit Mark-as-Read) sends the read receipt for
  everything up to the newest message, exactly as stock Telegram would.
- **Reads queued *before* ghost was enabled still go out — eventually.**
  A read that was already queued (pending push) when the user enables ghost
  is NOT discarded (the State subsystem's rule: nothing gives up on sync);
  the `shouldPushReadState()` proposal defers the push with a *delayed*
  retry until ghost is off — one re-check per minute, not a hot loop
  (reviewer R2 corrected the original proposal, which failed `.retry`
  immediately; the sync manager retries failures at once with no backoff,
  so an undelayed failure would spin. See
  `analysis/patches/w4-SynchronizePeerReadState.patch.txt` and
  `analysis/patches/r2-report.md`). So enabling ghost is not retroactive
  for a chat already marked read in the same session before the toggle.
- **Mentions / reactions / live locations stay "unseen" server-side too**
  (Tier-2 consume gates): the @-mention and reaction badges clear locally
  (the user did see them on screen) but the sender is not told the content
  was consumed.
- **Secret chats are not special-cased here.** The interactive-read gate
  covers them as well (their `readEncryptedHistory` push goes through the
  same funnel), which also means their autoremove countdowns do not start
  from a ghost read — the messages stay, unexpired, until a real read.

## What this module does NOT cover (other workers / out of scope)

- Hide Online Status (G3) and Hide Typing (G4) — Workers 5/6, same flags,
  different MTProto calls (`account.updateStatus`, `sendTyping`).
- Story stealth (G5/G6) — already in Swiftgram as `storyStealthMode` /
  `canUseStealthMode`; story views are a different RPC (`markStoryAsSeen`).
- The News feed's `feed.readFeed` mark — feed position, not a chat read tick.
- Inbound read states (another device marking a chat read,
  `updateReadHistoryInbox`) — server sync, must never be gated.

## Known gap: extension processes cannot see the flag yet

`SGSimpleSettings` stores the ghost flags in `UserDefaults.standard` only.
App extensions (Siri intents, notification service) run in their own
process and do not share the main app's `.standard` defaults, so
`GhostReadGate` reads `false` there today and the Siri "mark as read" /
notification-reply read paths would not be gated in those processes. The
gate already consults the app-group suite as a fallback; Worker 3 (or a
follow-up) must mirror the ghost flags into the app-group suite for the
gate to hold in extensions. Until then the gate is effective in the main
app process only — which covers every on-screen read path (chat open,
chat-list preview, chat-list mark-as-read).

## Verification (needs Mac/Xcode — NOT done on this Linux VM)

- `Make.py build` (full target; this module is small but its consumers are
  TelegramCore/TelegramUI) and `Make.py test --target
  //submodules/TelegramCore:TelegramCoreTests` (StateSync suite).
- Simulator: enable Ghost Mode + Secretly Read, open an unread chat,
  confirm no `readHistory` leaves the device (network log / server unread
  count unchanged) and the chat stays bold/unread in the list; disable it,
  reopen, confirm the receipt is sent and the badge clears.
- Also verify the deferred-push path: mark a chat read, enable ghost before
  the push fires, confirm no push while ghost is on and a push after it is
  turned off.
