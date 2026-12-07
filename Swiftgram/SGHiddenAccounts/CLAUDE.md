# SGHiddenAccounts — subsystem notes

Hidden accounts (Android H2) + per-account mute (H9, mute part only).
Spec: `~/workspace/swiftgram/analysis/APK_FEATURE_INVENTORY.md` §3.2 H2, H9.
Report + patch proposals: `~/workspace/swiftgram/analysis/patches/w10-report.md`.

## What this module is

- `SGHiddenAccounts` — the per-device store. Two id sets in app-group
  `UserDefaults` (suite `sgAppGroupIdentifier()`, shared with the
  NotificationService extension): hidden account ids
  (`sgHiddenAccountIds`) and muted account ids (`sgMutedAccountIds`).
  Accounts are keyed by raw `AccountRecordId.int64`; the module imports
  only Foundation + `SGAppGroupIdentifier`, so it is extension-safe.
- `SGHiddenAccountFiltering` — pure helpers for UI call sites
  (visible-subset filtering, cross-account unread sums, deliver-or-not).
- `SGHiddenAccountStrings` — Android source strings, verbatim, for
  reference only (shipped UI uses localised strings via Worker 3).

## Invariants (do not break these)

1. **Hiding is UI-only.** The account stays logged in; sync, cleanup and
   cache work keep running for it. Never filter `activeAccountContexts`
   at the `SharedAccountContext` level and never filter background
   maintenance loops in `AppDelegate` — filter only UI/badge/push
   surfaces (see the w10 patch proposals for the exact sites).
2. **The active account can never be hidden.** `setHidden(..., hidden:
   true, currentAccountId:)` returns `false` for the current account.
   This is what makes the app-icon badge safe: `applicationBadge` is
   current-account-only.
3. **No in-memory cache.** The NotificationService extension is a
   separate process; it must read the store fresh from `UserDefaults`
   on every notification. Do not add a cached `Set` to this class.
4. **No passcode here.** Show-account calls must be gated behind the
   hidden-chats passcode (H1/H8 worker) at the UI call site.
5. **This is NOT `hideAccountInNotifications`.** That
   `SGSimpleSettings` flag only omits the account *name* from a
   notification. A hidden account gets no notification and no badge at
   all; a muted account gets no notification but keeps its badge.

## Out of scope — "turn off account" (G7 Hard)

Suspending an account's MTProto connection (`TurboTurnOffAccount` /
`TurboTurnOnAccount`, ARSC `0x7f102b3d/3f`) is NOT attempted here. It
needs per-account connection suspension in TelegramCore without
logging out — the riskiest ghost-adjacent item in the inventory.
Mute (notification suppression) is the only H9 half implemented.

## Verification (needs Mac/Xcode — NOT done on this Linux VM)

- `Make.py build` (full `Telegram/Telegram` target) after adding this
  module to the app's deps; no build was run here, none is claimed.
- On-device: hide a non-active account → switcher row gone, tab-bar
  avatar badge drops by that account's unread, no push arrives for it,
  unhide behind passcode restores it; hiding the active account is
  refused; mute silences push but keeps the badge.
