import Foundation

/// Pure layout math for the folder tab bar. No UIKit: the host
/// (`ChatListFilterTabContainerNode`, an ASDisplayNode) owns all views and
/// animation; this only answers "how wide is each tab, how tall is the bar,
/// what scroll offset keeps the selected tab visible".
///
/// All sizes in points. `tabHeight` is clamped to 28...64 (Android "Tabs
/// height" has no documented bounds; the clamp keeps the stock
/// `ChatListFilterTabContainerNode` layout sane — below 28 pt the text
/// clips, above 64 pt the bar eats the list).
public enum SGFolderTabBarLayout {
    public static let minTabHeight: Double = 28
    public static let maxTabHeight: Double = 64
    public static let defaultTabHeight: Double = 44

    public static func clampedTabHeight(_ height: Double) -> Double {
        return min(maxTabHeight, max(minTabHeight, height))
    }

    /// Width of one tab's content. Text tabs size to their title; icon tabs
    /// are a fixed square-ish width; icon+text tabs add the icon width plus
    /// spacing. `charWidth` is the host's measured average glyph advance for
    /// the tab font (the host measures real text; this is only the fallback
    /// estimate used when the host has not measured yet). `horizontalPadding`
    /// is the per-side inset inside a tab.
    public static func tabWidth(
        title: String,
        style: SGFolderTabSettings.TabStyle,
        charWidth: Double = 8,
        horizontalPadding: Double = 12,
        iconWidth: Double = 20,
        iconTextSpacing: Double = 6
    ) -> Double {
        switch style {
        case .text:
            return Double(title.count) * charWidth + horizontalPadding * 2
        case .icon:
            return iconWidth + horizontalPadding * 2
        case .iconAndText:
            return iconWidth + iconTextSpacing + Double(title.count) * charWidth + horizontalPadding * 2
        }
    }

    /// Total content width of the bar for a tab list.
    public static func contentWidth(tabs: [SGFolderTab], settings: SGFolderTabSettings, charWidth: Double = 8) -> Double {
        return tabs.reduce(0) { $0 + tabWidth(title: $1.title, style: settings.style, charWidth: charWidth) }
    }

    /// Horizontal scroll offset that keeps the selected tab fully visible
    /// inside a viewport of `viewportWidth`, given each tab's width and the
    /// current offset. Returns the current offset unchanged when the
    /// selected tab is already fully visible; otherwise scrolls the minimum
    /// distance to reveal it. No-ops when all tabs fit (content <= viewport).
    public static func offsetToRevealSelected(
        tabWidths: [Double],
        selectedIndex: Int,
        viewportWidth: Double,
        currentOffset: Double
    ) -> Double {
        guard selectedIndex >= 0, selectedIndex < tabWidths.count else {
            return currentOffset
        }
        let total = tabWidths.reduce(0, +)
        guard total > viewportWidth else {
            return 0
        }
        var start: Double = 0
        for i in 0 ..< selectedIndex {
            start += tabWidths[i]
        }
        let end = start + tabWidths[selectedIndex]
        if start < currentOffset {
            return start
        }
        if end > currentOffset + viewportWidth {
            return end - viewportWidth
        }
        return currentOffset
    }

    /// Whether the bar needs horizontal scrolling at all.
    public static func needsScrolling(contentWidth: Double, viewportWidth: Double) -> Bool {
        return contentWidth > viewportWidth
    }
}
