import Foundation

/// In-app toast/banner model.
///
/// iOS has no Android-style toasts. The Android mod's Toast settings
/// (ARSC "Toast Notification(s)", "Toast Notification Margin/Padding/
/// Position/Text Size", "Toast Notification to Bottom", "Toast Type")
/// are therefore implemented as an in-app banner, presented through the
/// stock overlay the app already uses for transient feedback:
/// `UndoOverlayController` (`submodules/UndoUI`), which supports
/// position `.top` / `.bottom` and the content cases `.info(title:text:
/// timeout:customUndoText:)`, `.succeed(text:timeout:customUndoText:)`
/// and `.actionSucceeded(...)`.
///
/// This file is the model + pure layout math only. It does not import
/// UIKit / UndoUI, so the module stays dependency-free; the wiring
/// patch (`w15-UndoOverlayToast.patch.txt`) shows the exact
/// `UndoOverlayController` construction. Geometry uses `Double`
/// (points) instead of `CGFloat` for the same reason; the caller converts.

public enum SGToastBannerPosition: String, Codable, Equatable, CaseIterable {
    case top
    case bottom
}

public enum SGToastBannerType: String, Codable, Equatable, CaseIterable {
    /// Neutral informational banner (stock `.info`).
    case info
    /// Success banner (stock `.succeed`).
    case success
    /// Error banner (stock `.info` with a destructive-styled title;
    /// there is no stock error toast case, so the type is carried in
    /// the model and rendered by the presenter).
    case error
    /// Banner with an action button (stock `.actionSucceeded` /
    /// `.info` with `customUndoText`).
    case action
}

/// Settings for the in-app toast/banner. Persisted as the unified
/// `SGSimpleSettings` toast scalar keys (see `SGProForwardSettingsStore`).
///
/// Android's toast padding/text-size are deliberately NOT modelled
/// (audit D10-14): the stock `UndoOverlayController.Appearance` has no
/// padding/font fields, so such settings could never take effect and
/// must not ship as dead toggles. Margin maps to the overlay's
/// `sideInset`, which doubles as the top offset for top banners; the
/// bottom inset is additive on top of existing insets, not an absolute
/// distance from the edge.
public struct SGToastBannerSettings: Codable, Equatable {
    /// Top or bottom of the screen. Android: "Toast Notification to
    /// Bottom" (boolean) — modelled as a position so top is expressible.
    public var position: SGToastBannerPosition
    /// Overlay side inset in points (also the top offset for top
    /// banners). Android: "Toast Notification Margin".
    public var margin: Double
    /// Default banner type. Android: "Toast Type".
    public var type: SGToastBannerType
    /// How long the banner stays on screen, in seconds. Stock undo
    /// overlays use `timeout: nil` (until dismissed) or a few seconds;
    /// 3.0 matches the common transient-feedback duration.
    public var timeoutSeconds: Double

    public static let defaultSettings = SGToastBannerSettings(
        position: .bottom,
        margin: 16,
        type: .info,
        timeoutSeconds: 3.0
    )

    public init(
        position: SGToastBannerPosition = .bottom,
        margin: Double = 16,
        type: SGToastBannerType = .info,
        timeoutSeconds: Double = 3.0
    ) {
        self.position = position
        self.margin = margin
        self.type = type
        self.timeoutSeconds = timeoutSeconds
    }

    /// Clamps every value into its sane range. The settings UI must
    /// apply this before saving; the presenter applies it again
    /// defensively so a hand-edited backup can never produce a
    /// negative margin or a 200 pt font.
    public func validated() -> SGToastBannerSettings {
        return SGToastBannerSettings(
            position: position,
            margin: min(max(margin, 0), 64),
            type: type,
            timeoutSeconds: min(max(timeoutSeconds, 1), 10)
        )
    }
}

/// One banner to show.
public struct SGToastBannerModel: Equatable {
    public var text: String
    public var title: String?
    public var type: SGToastBannerType
    /// Optional action button title (e.g. "Undo"). When set, the
    /// presenter uses a stock content case with `customUndoText`.
    public var actionTitle: String?
    /// Overrides `settings.timeoutSeconds` for this banner. `nil`
    /// means "use the settings value".
    public var timeoutSeconds: Double?

    public init(text: String, title: String? = nil, type: SGToastBannerType = .info, actionTitle: String? = nil, timeoutSeconds: Double? = nil) {
        self.text = text
        self.title = title
        self.type = type
        self.actionTitle = actionTitle
        self.timeoutSeconds = timeoutSeconds
    }

    /// Effective timeout for this banner under the given settings.
    public func effectiveTimeout(settings: SGToastBannerSettings) -> Double {
        return timeoutSeconds ?? settings.validated().timeoutSeconds
    }
}

/// Pure banner geometry. Returns the banner rect (origin + size, in
/// points, in the container's coordinate space) for the given container
/// and measured text height. The caller positions the view; per the
/// repo rule, a reusable view never sets its own `frame`.
///
/// - Parameters:
///   - containerWidth / containerHeight: the presenting view's size.
///   - safeAreaTop / safeAreaBottom: the container's safe-area insets.
///   - textHeight: the measured height of the banner text (the caller
///     measures with the real font; stock overlay owns padding/font).
///   - settings: banner settings (validated inside).
public enum SGToastBannerLayout {
    public struct Rect: Equatable {
        public var x: Double
        public var y: Double
        public var width: Double
        public var height: Double

        public init(x: Double, y: Double, width: Double, height: Double) {
            self.x = x
            self.y = y
            self.width = width
            self.height = height
        }
    }

    public static func frame(
        containerWidth: Double,
        containerHeight: Double,
        safeAreaTop: Double,
        safeAreaBottom: Double,
        textHeight: Double,
        settings: SGToastBannerSettings
    ) -> Rect {
        let validated = settings.validated()
        // Fixed vertical padding of the stock overlay; not a setting (D10-14).
        let bannerHeight = textHeight + 24
        let width = max(0, containerWidth - validated.margin * 2)
        let x = validated.margin
        switch validated.position {
        case .top:
            return Rect(x: x, y: safeAreaTop + validated.margin, width: width, height: bannerHeight)
        case .bottom:
            return Rect(x: x, y: containerHeight - safeAreaBottom - validated.margin - bannerHeight, width: width, height: bannerHeight)
        }
    }

    /// Maps the settings position onto stock `UndoOverlayController
    /// .Position` (`.top` / `.bottom`). The wiring patch passes the
    /// returned string's corresponding enum case; this helper exists
    /// so the mapping is tested in one place, not re-decided per site.
    public static func undoOverlayPositionName(settings: SGToastBannerSettings) -> String {
        switch settings.validated().position {
        case .top:
            return "top"
        case .bottom:
            return "bottom"
        }
    }

    /// Maps the banner type onto the stock `UndoOverlayContent` case
    /// name the wiring patch should construct. `.error` has no stock
    /// case and maps to `.info` with the error styling carried by the
    /// title; see the patch for the exact construction.
    public static func undoOverlayContentCase(model: SGToastBannerModel) -> String {
        switch model.type {
        case .info, .error:
            return "info"
        case .success:
            return "succeed"
        case .action:
            return "actionSucceeded"
        }
    }
}
