# SGPatternLock — CLAUDE.md

Pattern lock (H8): a custom 3x3 pattern-draw unlock, the new part of the
app lock. The stock PIN lock stays untouched — the pattern is an
*alternative* unlock method (either unlocks), reusing the stock lock's
behaviour where possible.

## Files

- `PatternView.swift` — the 3x3 draw UI (9 dots, touch-drag path,
  connecting line, touched-dot highlight, intermediate-dot insertion,
  error shake). Owns no credential and no persistence.
- `PatternLockStore.swift` — per-scope hash storage (Keychain) +
  verification + failed-attempt handling. Only a salted, iterated
  SHA-256 digest is stored; the raw dot sequence is never persisted.
- `PatternLockViewController.swift` — setup / change / verify flows,
  cooldown UI, delegate callbacks to the host.
- `PatternLockStrings.swift` — the Android strings, in meaning, from the
  APK inventory §3.2 H8 (ARSC ids in the comments). Plain constants, not
  `PresentationStrings` entries, so the module builds without the app
  bundle (repo CLAUDE.md: `PresentationStrings` cannot be built in a test
  process).

## Design rules

- **Scopes are separate credentials.** `PatternLockScope.appLock` and
  `.hiddenChats` have independent Keychain records.
- **`.hiddenChats` is BLOCKED (R4, 2026-12-07).** Worker 9's hidden list
  is AES-GCM encrypted under a passcode-derived key that a pattern hash
  cannot produce, so a `.hiddenChats` pattern success cannot unlock the
  list as it stands. Worker 9 has not adopted the scope (zero
  references in `SGHiddenChats/`). Do not wire it as a hidden-chats
  unlock until the coordinator picks a design — see the R4 blocker in
  `analysis/patches/w11-hidden-chats.patch.txt`.
- **Failed attempts mirror the stock lock** (`PasscodeCredentialStore`):
  6 failures → 60 s cooldown, persisted, boot-aware, cleared on success.
- **A pattern success cannot mint a `PasscodeSession`.** The stock
  credential store is the only thing that can. Pattern unlock therefore
  goes through `AppLockContext.unlock()` (the same path a PIN success
  takes when no session consumer is waiting) and must never be used where
  a settings-scope session is required (e.g. changing the PIN). See the
  patch proposals in `analysis/patches/w11-*.patch.txt`.
- **The view never sets its own frame** (repo rule). The controller
  positions `PatternView`; the view lays its dots out from `bounds`.
- **Minimum pattern length is 4** — the Android lock-pattern convention.
  The TurboTel smali (`PatternView/a.smali`) was read for grid behaviour
  but does not state its minimum; confirm 4 against TurboTel behaviour
  during Mac verification, and change `PatternLockPattern.minimumLength`
  in one place if it differs.
- **Hashing is iterated SHA-256 (100k rounds), not PBKDF2.** The stock
  lock's `PasscodeCrypto.derive` (PBKDF2-HMAC-SHA256, 600k+ iterations,
  device-secret-bound) is stronger; swapping it in means adding a
  `PasscodeCore` dependency and a record `version = 2` with migration.
  The record format is versioned for exactly that.
- **Accessibility:** pattern drawing is a drag gesture VoiceOver cannot
  perform. The PIN must stay available as the accessible alternative;
  never make the pattern the only unlock method.

## Verification (Mac/Xcode only — nothing here can be verified on Linux)

- Build: the module has no dependencies, so it builds with any target
  that gains `//Swiftgram/SGPatternLock:SGPatternLock`. No target gains
  that dep yet — same status as `SGCalculatorGate` (no other BUILD
  references it); integration picks the wiring target.
- The pattern UI **cannot be verified from frames on Linux**: it needs
  the simulator + `simctl io recordVideo` + `tools/animation_sheet.py`
  per repo AGENTS.md (draw a pattern, check the line follows the finger,
  dots highlight, error shake, cooldown label). No build log substitutes.
- Logic worth a unit test on Mac (no test target exists yet for this
  module): `PatternLockPattern.isValid`, `intermediateDot` insertion
  (0→2 selects 1; 0→8 selects 4), hash determinism + mismatch, and the
  6-failure → 60 s cooldown with a fake clock (the store takes a `clock`
  closure for exactly this).
