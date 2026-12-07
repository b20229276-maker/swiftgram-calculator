# SGGhostOnline — port notes (Worker 5: ghost hide-online, G3)

Port of Android TurboTel/KRGram "Hide Online Status"
(`APK_FEATURE_INVENTORY.md` §3.1 G3; ARSC `0x7f1011c6`/`0x7f1011c7`,
dex `GhostHideStatus`): "Your online status will be hidden from others
(till you send a new message)".

## Findings (repo-wide grep, 2026-12-07)

| # | Site | Role | Gated by proposal? |
|---|---|---|---|
| 1 | `submodules/TelegramCore/Sources/State/ManagedAccountPresence.swift:56,60` — `AccountPresenceManagerImpl.updatePresence` | The ONLY `account.updateStatus` sender in the repo. Online: `offline: .boolFalse`, re-sent every 30 s. Offline: `offline: .boolTrue` once, timer invalidated. | Indirectly — via site 3. No edit proposed (see below). |
| 2 | `submodules/TelegramCore/Sources/Account/Account.swift:1283,1378,1382` — `Account.shouldKeepOnlinePresence` (`Promise<Bool>`) → `AccountPresenceManager` + `network.isUserOnline` | The single signal driving site 1. | No edit — it only forwards what site 3 sets. |
| 3 | `submodules/TelegramUI/Sources/SharedWakeupManager.swift:1150` — `updateAccounts` | The ONLY `true` producer of `shouldKeepOnlinePresence`: `primary && self.inForeground`. | **Yes — patch `w5-SharedWakeupManager.patch.txt`.** This is the gate. |
| 4 | `submodules/TelegramUI/Sources/SharedWakeupManager.swift:1197`, `submodules/TelegramUI/Sources/ApplicationContext.swift:871` | The `false` producers (background branch, `ApplicationContext.deinit`). | No change needed — already offline. |
| 5 | `submodules/TelegramCore/Sources/Account/Account.swift:1931` — standalone state manager | `shouldKeepOnlinePresence: .single(false)` (headless sync, no UI). | No change needed — already offline. |
| 6 | `submodules/TelegramCore/Sources/Network/Network.swift:973-976,1162-1163` — `Network.isUserOnline` → `NetworkEngineSession.setOnline` | Engine keepalive timing only (which session keepalive cadence to use). NOT a server-visible status ping. | No change — it inherits the gate automatically via site 2, and the resulting behaviour (keepalives as if backgrounded) is the stock backgrounded state. |

Also checked and excluded: `submodules/TelegramCore/Sources/State/AccountStateManager.swift:427-432`
(`messages.receivedQueue` qts acks are deferred while `shouldKeepOnlinePresence`
is false — stock background behaviour, a side effect of the gate, not a
second ping site); the Rust/MTProto engine and MtProtoKit contain no
`account.updateStatus` sender; `submodules/TelegramCore/Tests/NetworkTelemetryTests.swift:876`
only fakes the method name in a telemetry test.

## Why the gate sits in SharedWakeupManager, not in TelegramCore

`ManagedAccountPresence` is the natural-looking place for a second layer,
but gating at the single producer is *sufficient*: with
`shouldKeepOnlinePresence == false` the presence manager sends exactly
one `account.updateStatus(offline: true)` and its 30 s re-ping timer
never starts. A defence-in-depth patch inside `ManagedAccountPresence`
would need the flag plumbed through `Account`'s initializer from
TelegramUI — invasive, and it would duplicate the gate. That option is
documented (and rejected) in
`analysis/patches/w5-ManagedAccountPresence.patch.txt`.

(R2 correction: an earlier draft of these notes justified the rejection
partly on layering — "TelegramCore must never import an app-level
Swiftgram module". That blanket claim is wrong: TelegramCore's BUILD
already depends on `//Swiftgram/SGSimpleSettings:SGSimpleSettings` (and
`SGGTranslate`, `SGConfig`, `SGLogging`, …), and TelegramCore sources
already `import SGSimpleSettings` — e.g. `Network.swift`,
`TelegramEngineMessages.swift`. The layering argument is therefore not
the deciding one; sufficiency and the two-sources-of-truth risk are.
Workers 4 and 6 rely on the same precedent for their TelegramCore
imports of `SGGhostRead` / `SGGhostTyping`.)

## Side effects of the gate (all stock backgrounded-state behaviour)

* `Network.isUserOnline` becomes `false` → engine keepalive timing as if
  backgrounded (same as when the app is actually backgrounded).
* `AccountStateManager` defers `messages.receivedQueue` qts acks while
  presence is off (same as backgrounded). Updates still arrive; only the
  qts acknowledgement waits until presence resumes.
* No effect on message sending/receiving, sync, calls, or downloads.

## Honest limitation: re-exposure on activity (Android-identical)

The Telegram server marks an account online when it acts. Sending a message
(and, in principle, any other mutating request made while the app is in
use) re-exposes online status to other users until the client next reports
offline. The Android mod has exactly the same limitation — its own copy
says "(till you send a new message)". This port does NOT claim full
invisibility, and it must not be described as such in UI copy. Hiding the
online ping only covers the idle/foreground presence signal; it cannot
suppress the server-side online marking that follows the user's own
actions short of taking the account fully offline (G7, out of scope).

## Out of scope here (G7 — do NOT attempt in this module)

Per-account "Gets Offline / Gets Online" (`TurboTurnOffAccount` /
`TurboTurnOnAccount`, ARSC `0x7f1011c0`/`0x7f1011c1`) requires suspending
one account's MTProto connection without logging out. That is a
TelegramCore account-state-machine change, rated Hard in the inventory,
and is explicitly excluded from this worker. The global ghost toggle here
applies to every account's presence signal (the Android Ghost Mode master
switch is likewise global), which is not the same as per-account offline.

## Flag dependency (Worker 3 — LANDED, verified 2026-12-07)

`ghostModeEnabled` + `ghostHideOnlineStatus` are Worker 3's flags in
`SGSimpleSettings` (`Keys` `:114-116`, defaults `:281-283`, `@UserDefault`
properties `:435-442`, computed `isGhostHideOnlineStatusActive` `:688-689`),
and `SGGhostOnline` reads that computed property via
`SGSimpleSettings.shared` — the pattern Worker 3's header prescribes,
which sibling module `SGGhostTyping` also uses (aligned by reviewer R2).

Gap G-A note (see `SGGhostRead/README.md`): the flags still live in
`UserDefaults.standard` only, so extension processes cannot see them.
That does not affect this module — presence is gated in the main app
process only — but `hideOnlineActiveSignal()` now observes
`UserDefaults.didChangeNotification` with `object: nil` (R2 fix), so the
signal keeps firing if the flags are ever mirrored to the app-group
suite. The flags' own migration is a coordinator decision; see the R2
report (`analysis/patches/r2-report.md`).

## Verification needed on Mac/Xcode (cannot be done on this Linux VM)

1. `Make.py build --continueOnError` — the new `//Swiftgram/SGGhostOnline:SGGhostOnline`
   target and the `TelegramUI` dep on it must compile; `SGGhostOnline.swift`
   uses only Foundation + SGSimpleSettings + SwiftSignalKit, so it should be
   build-clean, but the `sgSimpleSettingsBoolSignal` operator spellings
   (`|>`, `then`, `distinctUntilChanged`) must be re-checked against the
   SwiftSignalKit version in-tree.
2. Apply `w5-SharedWakeupManager.patch.txt`, rebuild, and on a device/simulator:
   toggle Ghost Mode + Hide Online Status on while foregrounded and confirm
   (via network log / `account.updateStatus` telemetry) that only
   `offline: true` is sent and no 30 s re-ping follows; toggle off and
   confirm the online ping resumes.
3. Confirm toggling the setting mid-foreground flips presence immediately
   (the new `ghostOnlineDisposable` → `checkTasks()` path), with no app
   restart and no foreground/background transition.
4. Confirm no regression: qts acks resume when the gate opens; multi-account
   switching still reports presence only for the primary account.
