import Foundation
import UIKit
import Display

/// The calculator disguise — a `WindowCoveringView` that sits on top of the
/// whole Telegram UI (via `Window1.coveringView`, exactly like the legacy
/// data-import splash) until the secret code is entered.
///
/// Android source of truth: `com.omar.calc.MainActivity` (`classes12.dex`,
/// smali `MainActivity.smali`). Colours are the Android constants, converted
/// from their signed 32-bit values:
///   BG     #101014  (Android BG    = -0xefefec)
///   PANEL  #1B1B21  (Android PANEL = -0xe4e4df) — declared in Android but
///                   never used; the keypad background is BG, not PANEL
///   BTN    #2A2A33  (Android BTN   = -0xd5d5cd) — digit keys
///   MUTED  #8A8A94  (Android MUTED = -0x75756c) — preview text + C/⌫/%/± keys
///   TXT    #F5F5F7  (Android TXT   = -0xa0a09)  — display + digit text
///   ACCENT #FF9F0A  (Android ACCENT = -0x60f6)  — operator keys + "=" key
///   operator-key background #2C2C36 (Android -0xd3d3ca)
///   function-key background #24242C (Android -0xdbdbd4)
/// Layout (Android `buildUi`): display area padding 22/28/22/14 pt, preview
/// 18 pt grey right-aligned, display 44 pt white (shrinks to 36 pt when the
/// text is longer than 10 chars, 30 pt when longer than 16 — see `setDisplay`),
/// keypad padding 10/6/10/18 pt, 5 rows x 4 keys, key text 24 pt, keys fully
/// rounded (Android `round(..., 60)`), 5 pt key side margins, 6 pt row gaps.
/// Deliberate adaptation: Android splits the screen 1:2 by weight between
/// the display container and the keypad, which on a tall phone leaves a
/// ~280 pt display area with the text bottom-anchored; here the display area
/// is a fixed 130 pt and the keypad takes the rest, so the keys are taller
/// and there is less empty space above the preview. Everything else (padding,
/// gaps, margins, colours, font sizes) matches Android exactly.
///
/// Behaviour (`onKey` / `onEquals` / `openHidden`, smali-verified):
/// - Keys, in order:  C ⌫ % ÷ / 7 8 9 × / 4 5 6 − / 1 2 3 + / ± 0 . =
/// - Digits/operators append to `expr` (after a completed evaluation a digit
///   starts a fresh expression; an operator continues from the result).
/// - "⌫" deletes the last character; "C" clears everything.
/// - "±" flips the sign of the trailing number (Android scans back over
///   digits/".", then strips a leading "-" or prepends one). Verified
///   quirk, matched exactly: the scanned number holds only digits/".", so
///   it can never start with "-" and the strip branch is dead in both
///   implementations — "±" always prepends "-", and repeated presses
///   accumulate ("5" → "-5" → "--5", which still evaluates to 5).
/// - An operator key pressed when the expression already ends in an operator
///   replaces that operator.
/// - Live preview: after every key except "=" the expression is evaluated
///   (when it parses) and shown in the small grey preview label — except
///   when the expression is the secret code, a prefix of it, or an
///   extension of it: the secret is never evaluated for display, so its
///   result can never appear in the preview before "=" (or after). This is a
///   deliberate addition per the port spec — Android itself has NO live
///   preview: its `preview` TextView is written only by `onEquals` (the
///   expression, after a successful "="), `C` (""), the secret path ("") and
///   `openHidden` (""). After "=" the preview therefore keeps the expression
///   here too (see `updatePreviewForKey`), exactly as in Android; the only
///   divergence is that typing after "=" replaces the preview with the live
///   value of the new expression, where Android would keep showing the old
///   expression until the next "=" or "C".
/// - "=" with an empty expression does nothing.
/// - "=" with the secret code does NOT calculate — see `CalculatorGate`.
/// - "=" otherwise evaluates: preview shows the expression, display shows the
///   formatted result, `expr` becomes the result, `justEvaluated = true`.
/// - A bad expression or divide-by-zero shows "خطأ" and clears `expr`.
///
/// This view is a gate, not a vault (same as Android): nothing is encrypted
/// by the calculator. The Telegram session stays logged in behind it; the
/// gate only hides the UI until the code is entered.
public final class CalculatorGateView: WindowCoveringView {
    /// The calculator must cover everything Telegram-related, including a
    /// PIN/pattern lock screen already showing in the top presentation
    /// context when the app re-gates (see WindowCoveringView).
    public override var coversTopPresentationContext: Bool {
        return true
    }

    /// Called when the secret code was entered and Telegram may be revealed.
    /// The host (AppDelegate) must clear `coveringView` to dismiss the gate.
    /// If the host cannot reveal Telegram it must call `showOpenFailed()`.
    public var onUnlock: (() -> Void)?

    private let previewLabel = UILabel()
    private let displayLabel = UILabel()
    private var keyButtons: [UIButton] = []

    private var expr: String = ""
    private var justEvaluated: Bool = false

    /// Input cap, like a real calculator: bounds display truncation,
    /// huge-literal Infinity states, and unary-minus recursion depth
    /// from repeated "±" presses. Well above the secret code's length.
    private static let maxExpressionLength = 32

    private static let rows: [[String]] = [
        ["C", "⌫", "%", "÷"],
        ["7", "8", "9", "×"],
        ["4", "5", "6", "−"],
        ["1", "2", "3", "+"],
        ["±", "0", ".", "="],
    ]

    public override init(frame: CGRect) {
        super.init(frame: frame)
        self.backgroundColor = UIColor(red: 0x10 / 255.0, green: 0x10 / 255.0, blue: 0x14 / 255.0, alpha: 1.0)
        // VoiceOver must not reach the Telegram UI underneath the gate.
        self.accessibilityViewIsModal = true

        self.previewLabel.text = ""
        self.previewLabel.isAccessibilityElement = false
        self.previewLabel.textColor = UIColor(red: 0x8A / 255.0, green: 0x8A / 255.0, blue: 0x94 / 255.0, alpha: 1.0)
        self.previewLabel.font = UIFont.systemFont(ofSize: 18.0)
        self.previewLabel.textAlignment = .right
        self.addSubview(self.previewLabel)

        self.displayLabel.text = "0"
        self.displayLabel.textColor = UIColor(red: 0xF5 / 255.0, green: 0xF5 / 255.0, blue: 0xF7 / 255.0, alpha: 1.0)
        self.displayLabel.font = UIFont.systemFont(ofSize: 44.0)
        self.displayLabel.textAlignment = .right
        self.displayLabel.numberOfLines = 3
        self.displayLabel.adjustsFontSizeToFitWidth = false
        self.addSubview(self.displayLabel)

        for row in Self.rows {
            for title in row {
                let button = UIButton(type: .system)
                button.setTitle(title, for: .normal)
                button.titleLabel?.font = UIFont.systemFont(ofSize: 24.0)
                button.addTarget(self, action: #selector(self.keyPressed(_:)), for: .touchUpInside)
                button.accessibilityLabel = title
                if title == "=" {
                    button.setTitleColor(UIColor(red: 0x10 / 255.0, green: 0x10 / 255.0, blue: 0x14 / 255.0, alpha: 1.0), for: .normal)
                    button.backgroundColor = UIColor(red: 0xFF / 255.0, green: 0x9F / 255.0, blue: 0x0A / 255.0, alpha: 1.0)
                } else if ["÷", "×", "−", "+"].contains(title) {
                    button.setTitleColor(UIColor(red: 0xFF / 255.0, green: 0x9F / 255.0, blue: 0x0A / 255.0, alpha: 1.0), for: .normal)
                    button.backgroundColor = UIColor(red: 0x2C / 255.0, green: 0x2C / 255.0, blue: 0x36 / 255.0, alpha: 1.0)
                } else if ["C", "⌫", "%", "±"].contains(title) {
                    button.setTitleColor(UIColor(red: 0x8A / 255.0, green: 0x8A / 255.0, blue: 0x94 / 255.0, alpha: 1.0), for: .normal)
                    button.backgroundColor = UIColor(red: 0x24 / 255.0, green: 0x24 / 255.0, blue: 0x2C / 255.0, alpha: 1.0)
                } else {
                    button.setTitleColor(UIColor(red: 0xF5 / 255.0, green: 0xF5 / 255.0, blue: 0xF7 / 255.0, alpha: 1.0), for: .normal)
                    button.backgroundColor = UIColor(red: 0x2A / 255.0, green: 0x2A / 255.0, blue: 0x33 / 255.0, alpha: 1.0)
                }
                self.addSubview(button)
                self.keyButtons.append(button)
            }
        }
    }

    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override public func updateLayout(_ size: CGSize) {
        let safeTop = self.safeAreaInsets.top
        let safeBottom = self.safeAreaInsets.bottom
        let displayArea = CGRect(x: 22.0, y: safeTop + 28.0, width: size.width - 44.0, height: 130.0)
        self.previewLabel.frame = CGRect(x: displayArea.minX, y: displayArea.minY, width: displayArea.width, height: 24.0)
        self.displayLabel.frame = CGRect(x: displayArea.minX, y: displayArea.minY + 28.0, width: displayArea.width, height: 100.0)

        let keypadTop = displayArea.maxY + 14.0
        let keypad = CGRect(x: 10.0, y: keypadTop, width: size.width - 20.0, height: size.height - keypadTop - safeBottom - 18.0)
        // Android `makeKey` gives every key 5 pt left/right margins (10 pt
        // between keys, 5 pt + the keypad's 10 pt padding = 15 pt at the
        // edges); rows have a 6 pt top margin and the keypad 6 pt top / 18 pt
        // bottom padding, so the first row starts 12 pt below the keypad top
        // and rows are 6 pt apart.
        let keyWidth = (keypad.width - 4.0 * 10.0) / 4.0
        let keyHeight = (keypad.height - 12.0 - 18.0 - 4.0 * 6.0) / 5.0
        for (index, button) in self.keyButtons.enumerated() {
            let row = index / 4
            let column = index % 4
            let frame = CGRect(
                x: keypad.minX + 5.0 + CGFloat(column) * (keyWidth + 10.0),
                y: keypad.minY + 12.0 + CGFloat(row) * (keyHeight + 6.0),
                width: keyWidth,
                height: keyHeight
            )
            button.frame = frame
            button.layer.cornerRadius = min(frame.width, frame.height) / 2.0
            button.clipsToBounds = true
        }
    }

    override public func layoutSubviews() {
        super.layoutSubviews()
        self.updateLayout(self.bounds.size)
    }

    /// Android `openHidden()` failure path: Toast "تعذّر الفتح".
    public func showOpenFailed() {
        self.displayLabel.text = "تعذّر الفتح"
    }

    /// Called by the host after a successful unlock so the gate resets to a
    /// clean calculator (Android `openHidden` clears expr/preview/display).
    public func resetAfterUnlock() {
        self.clearExpression()
    }

    /// Clears any typed expression. The host calls this when the app
    /// enters the background while gated, so a partially (or fully) typed
    /// secret code is neither still on screen on return nor visible in
    /// the app-switcher snapshot.
    public func clearExpression() {
        self.expr = ""
        self.previewLabel.text = ""
        self.setDisplay("0")
        self.justEvaluated = false
    }

    @objc private func keyPressed(_ sender: UIButton) {
        guard let key = sender.title(for: .normal) else { return }
        self.onKey(key)
    }

    // MARK: - Android MainActivity.onKey, ported key by key

    private func onKey(_ key: String) {
        switch key {
        case "⌫":
            if !self.expr.isEmpty {
                self.expr.removeLast()
                if self.expr.isEmpty {
                    self.setDisplay("0")
                } else {
                    self.setDisplay(self.expr)
                }
            } else {
                // Nothing to delete (e.g. after an error cleared expr):
                // backspace returns to a clean "0" instead of leaving
                // "خطأ" on screen.
                self.previewLabel.text = ""
                self.setDisplay("0")
            }
            self.justEvaluated = false
        case "±":
            self.flipTrailingNumberSign()
            self.justEvaluated = false
        case "C":
            self.expr = ""
            self.previewLabel.text = ""
            self.setDisplay("0")
            self.justEvaluated = false
        case "=":
            self.onEquals()
        case "+", "−", "×", "÷", "%":
            if self.justEvaluated {
                self.justEvaluated = false
            }
            if self.expr.isEmpty {
                if key == "−" {
                    self.expr = "−"
                    self.setDisplay(self.expr)
                }
                return
            }
            if let last = self.expr.last, "+−×÷".contains(last), key != "%" {
                // Operator-after-operator replaces. "%" is a postfix
                // operator, never replaceable and never a replacement:
                // "50%" then "+" appends ("50%+…"), it must not delete
                // the percent; "5+" then "%" appends and errors on "=".
                self.expr.removeLast()
                self.expr.append(key)
            } else if self.expr.count < Self.maxExpressionLength {
                self.expr.append(key)
            }
            self.setDisplay(self.expr)
        default:
            // Digits and ".".
            if self.justEvaluated {
                self.expr = ""
                self.justEvaluated = false
            }
            if self.expr.count < Self.maxExpressionLength {
                self.expr.append(key)
            }
            self.setDisplay(self.expr)
        }
        self.updatePreviewForKey(key)
    }

    /// Live preview (see the header note: Android has no live preview — its
    /// `preview` is written only by `onEquals`, `C` and `openHidden`. This
    /// module evaluates after every other key per the port spec, but NEVER
    /// after "=", where it would overwrite what `onEquals` just wrote:
    /// after a successful "=" the preview must keep showing the expression
    /// (Android `onEquals` line 225), and after the secret "=" it must stay
    /// "" — evaluating the secret expression there would display its value
    /// value in the preview. `updatePreview` additionally suppresses
    /// the preview for the secret code and its prefixes/extensions.
    private func updatePreviewForKey(_ key: String) {
        guard key != "=" else { return }
        self.updatePreview()
    }

    private func flipTrailingNumberSign() {
        guard !self.expr.isEmpty else { return }
        let end = self.expr.endIndex
        var start = end
        while start > self.expr.startIndex {
            let previous = self.expr.index(before: start)
            let c = self.expr[previous]
            if c.isNumber || c == "." {
                start = previous
            } else {
                break
            }
        }
        guard start < end else { return }
        let number = String(self.expr[start..<end])
        let prefix = String(self.expr[..<start])
        // Toggle, never accumulate (deep-04 M1): the trailing number scan
        // stops at '-', so the sign lives at the end of `prefix`. Strip it
        // only when it is a unary sign (start of expression, or right
        // after an operator / '(') — a binary '−'/'-' in "5−3" must stay,
        // and ± there inserts a unary '-' instead ("5−-3", which the
        // evaluator parses). Repeated ± therefore alternates -5 / 5
        // instead of building a "-----5" sign run.
        if let sign = prefix.last, sign == "-" || sign == "\u{2212}" {
            let beforeSign = prefix.dropLast()
            if beforeSign.isEmpty || "+-\u{2212}×÷(".contains(beforeSign.last!) {
                self.expr = String(beforeSign) + number
                self.setDisplay(self.expr)
                return
            }
        }
        if self.expr.count < Self.maxExpressionLength {
            self.expr = prefix + "-" + number
        } else {
            return
        }
        self.setDisplay(self.expr)
    }

    private func onEquals() {
        guard !self.expr.isEmpty else { return }
        let compact = self.expr.replacingOccurrences(of: " ", with: "")
        if CalculatorGate.isSecretCode(compact) {
            self.previewLabel.text = ""
            self.displayLabel.text = "…"
            self.onUnlock?()
            return
        }
        var evaluator = CalculatorEvaluator(self.expr)
        do {
            let value = try evaluator.parse()
            let result = CalculatorEvaluator.format(value)
            self.previewLabel.text = self.expr
            // Direct setText, no font resize: Android `onEquals` sets the
            // result text without calling `setDisplay`, so the font stays at
            // whatever size the expression's length last selected.
            self.displayLabel.text = result
            self.expr = result
            self.justEvaluated = true
        } catch {
            self.previewLabel.text = ""
            self.displayLabel.text = "خطأ"
            self.expr = ""
            self.justEvaluated = true
        }
    }

    private func updatePreview() {
        guard !self.expr.isEmpty else {
            self.previewLabel.text = ""
            return
        }
        // Never evaluate the secret code for the preview: while it is
        // being typed (prefix), complete, or extended with more keys,
        // the preview stays blank so its result is never displayed
        // before "=" is pressed.
        let compact = self.expr.replacingOccurrences(of: " ", with: "")
        guard !CalculatorGate.shouldSuppressPreview(forCompactExpression: compact) else {
            self.previewLabel.text = ""
            return
        }
        var evaluator = CalculatorEvaluator(self.expr)
        if let value = try? evaluator.parse() {
            self.previewLabel.text = CalculatorEvaluator.format(value)
        } else {
            self.previewLabel.text = ""
        }
    }

    /// Android `setDisplay`: empty shows "0"; font shrinks with length
    /// (>10 chars -> 36 pt, >16 chars -> 30 pt, otherwise 44 pt).
    private func setDisplay(_ text: String) {
        let shown = text.isEmpty ? "0" : text
        self.displayLabel.text = shown
        self.updateDisplayFont(for: shown)
    }

    private func updateDisplayFont(for text: String) {
        let size: CGFloat
        if text.count > 16 {
            size = 30.0
        } else if text.count > 10 {
            size = 36.0
        } else {
            size = 44.0
        }
        self.displayLabel.font = UIFont.systemFont(ofSize: size)
    }
}
