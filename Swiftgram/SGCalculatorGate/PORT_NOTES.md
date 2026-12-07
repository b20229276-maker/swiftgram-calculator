# SGCalculatorGate — port notes (Worker 1: calculator UI + evaluator)

Port of Android `com.omar.calc.MainActivity` (`classes12.dex`, 3 classes,
10 KB) — the calculator disguise / gate from the repack APK
(`APK_FEATURE_INVENTORY.md` §2). Verified line by line against
`analysis/calc_disasm.txt` and the apktool smali
`analysis/apktool_out/smali_classes12/com/omar/calc/MainActivity.smali`
(+ `MainActivity$Evaluator.smali`).

## What was verified (2026-12-07, second pass)

| Area | Smali source | Result |
|---|---|---|
| Secret code + variants | `MainActivity.smali:25`, `onEquals` lines 832/841/849 | Exact: `962000×964000+2` / `*` / `x`; checked on `=` before any evaluation, spaces removed. `CalculatorGate.isSecretCode` matches. |
| Evaluator grammar | `Evaluator.smali` (`parse`/`expr`/`term`/`unary`/`postfix`/`atom`) | Exact recursive-descent port, incl. optional-`)` consume in `atom` (`(2+3` = 5), `%` postfix dividing by 100, `div0`/`bad`/`num` errors. |
| `fmt()` | `MainActivity.smali:75-190` | Exact incl. 1e-9 / 1e15 integer branch and `%.8f` trailing-zero strip. One fix: non-finite rendering (see below). |
| `onKey` branches | `onKey` lines 945-1479 | Exact: ⌫, ±, C, `=`, operator-replace (`+−×÷%`), empty-expr `−`, digit/`"."` + `justEvaluated` reset. |
| `±` quirk | `onKey` pswitch_1 | Matched exactly, including the dead strip branch: the scanned number holds only digits/`.`, so `±` always prepends `-` (`5` → `-5` → `--5`, still evaluates to 5). |
| `setDisplay` font shrink | `setDisplay` lines 1563-1600 | Exact: >10 chars → 36 pt, >16 → 30 pt, else 44 pt; empty → `0`. |
| Colours | Static fields lines 15-29 | Exact: BG `#101014`, TXT `#F5F5F7`, MUTED `#8A8A94`, ACCENT `#FF9F0A`, operator bg `#2C2C36`, function bg `#24242C`, digit bg `#2A2A33`, `=` text `#101014`. Note: `PANEL #1B1B21` is declared in Android but never used — the keypad background is BG. |
| Key layout | `buildUi` + `makeKey` | Fixed to match exactly: 5 pt key side margins (15 pt at edges, 10 pt between keys), 6 pt row gaps, first row 12 pt below keypad top (6 pt keypad padding + 6 pt row margin), keypad padding 10/6/10/18, key text 24 pt, fully rounded keys (`round(..., 60)`). |
| `openHidden` | Lines 1480-1543 | Success path is split across the host: `onUnlock` → AppDelegate clears `coveringView` and calls `resetAfterUnlock()` (expr/preview/display reset, as Android does after `startActivity`). Failure path: Android shows a Toast `تعذّر الفتح`; here `showOpenFailed()` puts the same text in the display (no toast mechanism in the gate). Since the W2 fix, AppDelegate's `onUnlock` calls it when `mainWindow` is nil (the only failure mode of the iOS reveal) and sets `isUnlockedThisLaunch` only after the reveal succeeds. |

## Bugs found and fixed in this pass

1. **`updatePreview()` ran after `=` and overwrote `onEquals`' result.**
   `onKey` called `updatePreview()` unconditionally, so after `2+3=` the
   preview showed `5` instead of the expression `2+3` (Android `onEquals`
   line 225 sets preview = expression). Fixed: `updatePreviewForKey(_:)`
   skips `"="`.
2. **The secret code's value leaked into the preview.** Same cause: after
   the secret `=`, the trailing preview evaluation displayed `927368000002`
   (the value of `962000×964000+2`) while Android leaves the preview `""`.
   Fixed by (1).
3. **`onEquals` resized the display font; Android does not.** Swift called
   `updateDisplayFont(for: result)` on success; Android sets the result
   text directly without `setDisplay`, so the font stays at the size the
   expression's length last selected (e.g. a 22-char expression giving `1`
   stays 30 pt in Android, jumped to 44 pt here). Removed the call.
4. **`fmt()` rendered non-finite values differently.** Java
   `String.format("%.8f")` gives `Infinity` / `-Infinity` / `NaN`; Swift's
   `String(format:)` gives `inf` / `-inf` / `nan`. Mapped explicitly in
   `CalculatorEvaluator.format(_:)` (reachable only via overflow, e.g.
   `1e308×10`).

## Deliberate divergences from Android (not bugs)

- **Live preview.** Android has NO live preview: its `preview` TextView is
  written only by `onEquals` (expression), `C` (`""`), the secret path
  (`""`) and `openHidden` (`""`). The `ui: Handler` field is created and
  never used; there is no TextWatcher. This module evaluates after every
  key except `=` per the port spec (a better calculator, and what the spec
  asked for). Consequence: typing after `=` replaces the preview with the
  live value of the new expression, where Android keeps the old expression
  until the next `=` or `C`. The inventory's §2.2 claim of "live preview
  evaluation" in Android is wrong — see the report.
- **Display-area proportions.** Android splits the screen 1:2 by weight
  between the display container and the keypad (~280 pt display area on a
  tall phone, text bottom-anchored). Here the display area is a fixed
  130 pt and the keypad takes the rest, so keys are taller and there is
  less empty space above the preview. Padding, gaps, margins, colours and
  font sizes match Android exactly.
- **Safe area.** Android draws under no iOS safe area; `updateLayout`
  offsets by `safeAreaInsets` (top for the status area, bottom for the home
  indicator). Correct iOS adaptation.
- **`isEnabled` / `isUnlockedThisLaunch`.** No Android equivalent: a DEBUG
  `--sg-no-calculator-gate` launch argument and an in-memory
  unlocked-this-launch flag so background/foreground does not re-gate
  (Android: once `LaunchActivity` is open it stays open). Deliberately NOT
  persisted — a killed app always starts gated.

## Negligible differences (noted, not changed)

- `atom()` / `±` scan use Swift `Character.isNumber` where Java uses
  `Character.isDigit`. `isNumber` is broader (e.g. `²`, `½`), but the
  expression can only contain what the keys produce (ASCII digits, `.`,
  operators, `-`), so the difference is unreachable.
- `fmt()` uses Swift `value.rounded()` (ties away from zero) where Java
  uses `Math.rint` (ties to even). The integer branch only triggers within
  1e-9 of an integer, where both round to the same integer, so the results
  are identical.

## Host contract (AppDelegate — owned by another worker, read-only check)

`submodules/TelegramUI/Sources/AppDelegate.swift:474-491` already wires
the gate: `CalculatorGateView` as `mainWindow.coveringView` when
`CalculatorGate.isEnabled && !isUnlockedThisLaunch`; `onUnlock` sets
`isUnlockedThisLaunch = true`, calls `resetAfterUnlock()`, clears
`coveringView`. `//Swiftgram/SGCalculatorGate:SGCalculatorGate` is already
in `submodules/TelegramUI/BUILD:15`. No patch proposal from this worker
was needed.

## Verification needed on Mac/Xcode (cannot be done on this Linux VM)

1. `Make.py build --continueOnError` — the `//Swiftgram/SGCalculatorGate`
   target must compile under `-warnings-as-errors`; the `TelegramUI` dep
   on it must link.
2. On a simulator/device (iPhone 13 Pro Max): launch shows the calculator
   only (no Telegram visible); type `962000 × 964000 + 2` `=` → Telegram
   appears; relaunch shows the calculator again (killed app re-gates);
   background/foreground does not re-gate.
3. Calculator checks: `2+3=` → preview `2+3`, display `5`; `1/0=` →
   `خطأ`; `50%` live preview `0.5`; `5 ± ±` → display `--5`, `=` → `5`;
   long expression shrinks the display font at 11 and 17 chars; result
   after `=` keeps the expression's font size; `1e308×10=` → `Infinity`.
4. Visual check per `AGENTS.md`: record the gate, confirm keypad fills
   the screen without clipping on the 13 Pro Max (428×926 pt) and that the
   display area does not overlap the status area; rotate to landscape and
   confirm the keypad still lays out (keys will be short and wide — no
   Android landscape reference exists).
