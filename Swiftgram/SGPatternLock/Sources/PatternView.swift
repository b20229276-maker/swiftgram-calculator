import Foundation
import UIKit

/// Delegate for the pattern-draw view. The view owns no credential and no
/// persistence: it reports a completed draw and the host
/// (`PatternLockViewController`) decides what it means (setup / confirm /
/// verify). The raw dot sequence is handed over once, then forgotten by
/// the view (it clears its own path on the next touch).
public protocol PatternViewDelegate: AnyObject {
    /// A complete pattern was drawn (finger lifted, length >= minimum).
    func patternView(_ view: PatternView, didCompletePattern pattern: [Int])
    /// The finger was lifted on a pattern shorter than the minimum.
    func patternView(_ view: PatternView, didDrawShortPattern pattern: [Int])
}

/// A custom 3x3 pattern-draw view — the new UI of H8. Android source of
/// truth: `Lturbotel/Components/PatternView/a;` (smali in
/// `apktool_out/smali_classes5/turbotel/Components/PatternView/a.smali`),
/// which draws 9 dots on a 3x3 grid with a connecting path and touched-dot
/// drawables (`pattern_circle_blue/green/white.png`,
/// `pattern_btn_touched/pattern_button_untouched.png`).
///
/// Behaviour ported from that view:
/// - 9 dots, row-major indices 0...8; a dot can be used only once per draw.
/// - Touch-drag path: the line follows the finger, through every touched
///   dot, and ends at the current touch point while drawing.
/// - Touched dots are highlighted (filled); untouched dots are rings.
/// - A straight drag over an intermediate dot selects it too (e.g.
///   0 -> 2 also selects 1): the view inserts the dot the segment passes
///   through, exactly as a lock-pattern grid does.
/// - A light haptic ticks on each newly touched dot.
///
/// Colours follow the Android drawables in meaning, not pixel values:
/// normal ring = system grey, touched dot + line = system blue (Android
/// `pattern_circle_blue`), error state = system red (Android has no red
/// drawable; the error colour is new, matching the stock passcode lock's
/// error presentation, which shakes and reddens).
///
/// Layout: the view never sets its own `frame` (repo rule — the parent
/// positions it; see root `CLAUDE.md`, "View frame ownership"). Dot
/// geometry is derived from `bounds` in `layoutSubviews`, so rotation and
/// size-class changes re-lay the grid.
public final class PatternView: UIView {
    public weak var delegate: PatternViewDelegate?

    /// Set by the host to refuse input (e.g. during the 60 s cooldown).
    public var isInputEnabled: Bool = true {
        didSet {
            if !self.isInputEnabled {
                self.cancelCurrentDraw()
            }
        }
    }

    private enum DotState {
        case normal
        case touched
        case error
    }

    private let dotCountPerSide = 3
    private let dotRadius: CGFloat = 10.0
    private let dotHitRadius: CGFloat = 36.0

    private var dotCenters: [CGPoint] = []
    private var touchedDots: [Int] = []
    private var currentTouchPoint: CGPoint?
    private var isDrawing: Bool = false
    private var errorState: Bool = false
    /// The one touch that owns the current draw (audit M7): a second
    /// finger must not reset or complete the first finger's pattern,
    /// which would manufacture a wrong attempt toward the cooldown.
    private weak var activeTouch: UITouch?

    private let feedbackGenerator = UIImpactFeedbackGenerator(style: .light)

    public override init(frame: CGRect) {
        super.init(frame: frame)
        self.backgroundColor = .clear
        self.isAccessibilityElement = true
        self.accessibilityLabel = "Pattern lock"
        self.accessibilityHint = "Draw your pattern by dragging across the dots"
        self.accessibilityTraits = .allowsDirectInteraction
    }

    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - Geometry

    public override func layoutSubviews() {
        super.layoutSubviews()
        self.layoutDotCenters()
    }

    private func layoutDotCenters() {
        let side = min(self.bounds.width, self.bounds.height)
        // The grid occupies the central square, inset so the outer dots'
        // hit areas stay inside the view.
        let gridSize = side - 2.0 * self.dotHitRadius
        guard gridSize > 0 else {
            self.dotCenters = []
            return
        }
        let originX = (self.bounds.width - gridSize) / 2.0
        let originY = (self.bounds.height - gridSize) / 2.0
        let step = gridSize / 2.0
        var centers: [CGPoint] = []
        for row in 0..<self.dotCountPerSide {
            for column in 0..<self.dotCountPerSide {
                centers.append(CGPoint(x: originX + CGFloat(column) * step, y: originY + CGFloat(row) * step))
            }
        }
        self.dotCenters = centers
    }

    private func dotIndex(at point: CGPoint) -> Int? {
        var bestIndex: Int?
        var bestDistance: CGFloat = .greatestFiniteMagnitude
        for (index, center) in self.dotCenters.enumerated() {
            let distance = hypot(point.x - center.x, point.y - center.y)
            if distance < self.dotHitRadius, distance < bestDistance {
                bestDistance = distance
                bestIndex = index
            }
        }
        return bestIndex
    }

    /// The dot a straight segment passes through between two dots, if any.
    /// The midpoint of the segment is a grid dot exactly when both index
    /// sums are even (e.g. 0 -> 2 passes through 1; 0 -> 8 passes through
    /// 4; 0 -> 1 passes through nothing).
    private func intermediateDot(from first: Int, to second: Int) -> Int? {
        let firstRow = first / 3, firstColumn = first % 3
        let secondRow = second / 3, secondColumn = second % 3
        let midRowSum = firstRow + secondRow
        let midColumnSum = firstColumn + secondColumn
        guard midRowSum % 2 == 0, midColumnSum % 2 == 0 else { return nil }
        let middle = (midRowSum / 2) * 3 + (midColumnSum / 2)
        guard middle != first, middle != second else { return nil }
        return middle
    }

    private func addDot(_ index: Int) {
        guard !self.touchedDots.contains(index) else { return }
        if let last = self.touchedDots.last, let middle = self.intermediateDot(from: last, to: index), !self.touchedDots.contains(middle) {
            self.touchedDots.append(middle)
        }
        self.touchedDots.append(index)
        self.feedbackGenerator.impactOccurred()
        self.updateAccessibilityValue()
        self.setNeedsDisplay()
    }

    private func updateAccessibilityValue() {
        self.accessibilityValue = "\(self.touchedDots.count) dots selected"
    }

    // MARK: - Touch handling

    public override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard self.isInputEnabled, self.activeTouch == nil, let touch = touches.first else { return }
        self.activeTouch = touch
        self.errorState = false
        self.touchedDots = []
        self.isDrawing = true
        let point = touch.location(in: self)
        self.currentTouchPoint = point
        if let index = self.dotIndex(at: point) {
            self.addDot(index)
        }
        self.setNeedsDisplay()
    }

    public override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard self.isInputEnabled, self.isDrawing, let touch = self.activeTouch, touches.contains(touch) else { return }
        let point = touch.location(in: self)
        self.currentTouchPoint = point
        if let index = self.dotIndex(at: point) {
            self.addDot(index)
        }
        self.setNeedsDisplay()
    }

    public override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard self.isDrawing, let touch = self.activeTouch, touches.contains(touch) else { return }
        self.activeTouch = nil
        self.isDrawing = false
        self.currentTouchPoint = nil
        let pattern = self.touchedDots
        self.setNeedsDisplay()
        if pattern.count >= PatternLockPattern.minimumLength {
            self.delegate?.patternView(self, didCompletePattern: pattern)
        } else if !pattern.isEmpty {
            self.delegate?.patternView(self, didDrawShortPattern: pattern)
        }
    }

    public override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = self.activeTouch, touches.contains(touch) else { return }
        self.cancelCurrentDraw()
    }

    private func cancelCurrentDraw() {
        self.activeTouch = nil
        self.isDrawing = false
        self.currentTouchPoint = nil
        self.touchedDots = []
        self.setNeedsDisplay()
    }

    // MARK: - Host control

    /// Clears the drawn path (called by the host after it has consumed a
    /// pattern, and after an error is acknowledged).
    public func clear() {
        self.activeTouch = nil
        self.errorState = false
        self.touchedDots = []
        self.currentTouchPoint = nil
        self.isDrawing = false
        self.updateAccessibilityValue()
        self.setNeedsDisplay()
    }

    /// Error presentation: red dots + line, plus a shake — the same idiom
    /// as the stock passcode lock's `animateError` (shake the entry, do not
    /// navigate away). The host clears it with `clear()`.
    public func showError() {
        self.errorState = true
        self.setNeedsDisplay()
        let shake = CAKeyframeAnimation(keyPath: "transform.translation.x")
        shake.values = [-12.0, 12.0, -8.0, 8.0, -4.0, 4.0, 0.0]
        shake.keyTimes = [0.0, 0.15, 0.3, 0.45, 0.6, 0.75, 1.0]
        shake.duration = 0.4
        self.layer.add(shake, forKey: "sg-pattern-error-shake")
        UIAccessibility.post(notification: .announcement, argument: PatternLockStrings.wrongPattern)
    }

    // MARK: - Drawing

    public override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext(), !self.dotCenters.isEmpty else { return }

        let lineColor: UIColor = self.errorState ? .systemRed : .systemBlue
        let touchedFill: UIColor = self.errorState ? .systemRed : .systemBlue
        let ringColor: UIColor = .systemGray

        // Connecting path: through the touched dots, then (while drawing)
        // on to the finger.
        if !self.touchedDots.isEmpty {
            let path = UIBezierPath()
            path.move(to: self.dotCenters[self.touchedDots[0]])
            for index in self.touchedDots.dropFirst() {
                path.addLine(to: self.dotCenters[index])
            }
            if let current = self.currentTouchPoint, self.isDrawing {
                path.addLine(to: current)
            }
            lineColor.setStroke()
            path.lineWidth = 4.0
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            path.stroke()
        }

        // Dots: rings for untouched, filled for touched.
        for (index, center) in self.dotCenters.enumerated() {
            let isTouched = self.touchedDots.contains(index)
            if isTouched {
                context.setFillColor(touchedFill.cgColor)
                context.fillEllipse(in: CGRect(x: center.x - self.dotRadius, y: center.y - self.dotRadius, width: 2.0 * self.dotRadius, height: 2.0 * self.dotRadius))
                context.setFillColor(UIColor.systemBackground.cgColor)
                context.fillEllipse(in: CGRect(x: center.x - self.dotRadius / 2.5, y: center.y - self.dotRadius / 2.5, width: 2.0 * self.dotRadius / 2.5, height: 2.0 * self.dotRadius / 2.5))
            } else {
                context.setStrokeColor(ringColor.cgColor)
                context.setLineWidth(2.0)
                context.strokeEllipse(in: CGRect(x: center.x - self.dotRadius, y: center.y - self.dotRadius, width: 2.0 * self.dotRadius, height: 2.0 * self.dotRadius))
            }
        }
    }
}
