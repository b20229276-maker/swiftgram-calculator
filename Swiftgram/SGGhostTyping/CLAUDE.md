# SGGhostTyping

Ghost Mode — Hide Typing (Android spec §3.1 G4: `GhostHideTyping`).

## What it does

Suppresses the **network send** of typing / sending / recording / uploading /
playing-game / sticker-choosing / emoji-interaction / speaking-in-call
indicators while Ghost Mode + Hide Typing are on. Local UI is never gated:
the composer, recording indicator, upload progress and sticker panel keep
working exactly as before.

## Files

- `Sources/GhostActivityKind.swift` — mirrors `PeerInputActivity`
  case-for-case (no TelegramCore import; this module stays
  Foundation + SGSimpleSettings only).
- `Sources/GhostTypingGate.swift` — `GhostTypingGate.isHideTypingActive`,
  `.shouldSendActivity(_:)`, `.shouldSendDraftStop()`.

## The choke point

All outbound activity funnels through `requestActivity` in
`submodules/TelegramCore/Sources/State/ManagedLocalInputActivities.swift`
(the only issuer of `messages.setTyping` / `messages.setEncryptedTyping`
for local activities). One guard there covers every kind, cloud and secret
chats. Patch proposals live in `~/workspace/swiftgram/analysis/patches/
w6-*.patch.txt`; the module itself edits no TelegramCore/TelegramUI file.

## Dependency

`SGSimpleSettings.shared.isGhostHideTypingActive` (Worker 3, landed
2026-12-07: `ghostModeEnabled` + `ghostHideTyping`, computed
`isGhostHideTypingActive`). This module originally read the two raw
properties; reviewer R2 aligned it to the computed API Worker 3's header
prescribes, matching `SGGhostOnline`.

## Verification (needs Mac/Xcode — not done here)

- `Make.py build` with the P0 patch applied; the module must be added as a
  dep of `//submodules/TelegramCore:TelegramCore` (P0 patch site),
  `//submodules/TelegramUI:TelegramUI`, `//submodules/TelegramCallsUI`,
  and any other target whose patched file imports it.
- Behaviour: with Hide Typing on, type in a chat and confirm (proxy /
  server log) no `messages.setTyping` is issued, while the local composer
  and recording UI behave normally; toggle it off mid-typing and confirm
  the next keystroke sends again.
