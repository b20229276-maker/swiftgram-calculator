import Foundation

/// Folder-tab settings — the iOS port of Android TurboTel "Tabs Settings"
/// (ARSC 0x7f10292e: 'Tabs Settings', 'Show Tabs on Bottom', 'Tabs Style',
/// 'Icon Tabs', 'Sort Tabs', 'Change Tabs on Swipe', 'Hide Tabs',
/// 'Hide Tabs on Scroll', 'Infinite Swipe Among Tabs',
/// 'Merge groups and supergroups tabs', 'Tabs height').
///
/// Storage: the `SGSimpleSettings` `folderTabs*` keys in
/// `UserDefaults.standard` — the single source of truth (audit D10-02).
/// This store reads/writes those exact key strings directly (no import,
/// so the module stays dependency-free); the settings UI writes the same
/// keys through `SGSimpleSettings`, and backup snapshots them. The old
/// module-local `sg.folderTabs.*` keys are migrated and deleted by
/// `SGSimpleSettings.migrateLegacyDualStores()`.
///
/// Defaults mirror Android where Android has a default, and stock iOS
/// behaviour otherwise: tabs on TOP (stock position), text tabs, swipe to
/// change on, no infinite swipe, no merge, tabs visible.
public struct SGFolderTabSettings: Codable, Equatable {
    public enum TabStyle: String, Codable, CaseIterable {
        /// Text label only (stock iOS folder tabs).
        case text
        /// Folder emoticon/icon only (Android "Icon Tabs").
        case icon
        /// Icon + text.
        case iconAndText
    }

    public enum SortOrder: String, Codable, CaseIterable {
        /// Server/sync order of the stock folders (default).
        case folderOrder
        /// Alphabetical by title.
        case alphabetical
        /// Most unread first; ties fall back to folder order.
        case unreadFirst
        /// A user-defined order, stored in `customOrder` (folder ids).
        case custom
    }

    /// Android "Show Tabs on Bottom". Default false: stock iOS tabs sit above
    /// the chat list. When true the host must move the tab container below
    /// the list (see the ChatListController patch proposal); this flag alone
    /// does not move anything.
    public var showOnBottom: Bool
    /// Android "Tabs Style" / "Icon Tabs".
    public var style: TabStyle
    /// Android "Sort Tabs".
    public var sortOrder: SortOrder
    /// Folder ids (Int32, 0 = All) in user-defined order; only used when
    /// `sortOrder == .custom`. Ids absent from the list keep their relative
    /// folder order and are appended after the listed ones.
    public var customOrder: [Int32]
    /// Android "Hide Tabs": hide the whole tab bar (folders still selectable
    /// via the folder-management screen).
    public var hideTabs: Bool
    /// Android "Hide Tabs on Scroll": collapse the bar while scrolling down,
    /// restore on scroll up / scroll stop. Driven by
    /// `SGTabVisibilityController`; this is only the switch.
    public var hideOnScroll: Bool
    /// Android "Change Tabs on Swipe": horizontal swipe on the chat list
    /// switches to the neighbouring folder tab.
    public var changeOnSwipe: Bool
    /// Android "Infinite Swipe Among Tabs": swiping past the last tab wraps
    /// to the first (and vice versa).
    public var infiniteSwipe: Bool
    /// Android "Merge groups and supergroups tabs": show one combined
    /// Groups tab instead of separate Groups / Supergroups tabs. Only
    /// applies to tabs whose folder categories are exactly groups-only /
    /// supergroups-only; see `SGFolderTab.kind` and the missing-seam note in
    /// w14-report.md. R5: stock `ChatListFilterData.categories` has NO
    /// supergroups member, so the host must classify by inspecting the
    /// folder's included peer types, not by reading categories — until
    /// it does, the merge rule never fires (safe but dead).
    public var mergeGroupsAndSupergroups: Bool
    /// Android "Tabs height" in points. Stock iOS tab bar height is ~44 pt;
    /// values are clamped to 28...64 by the layout helper.
    public var tabHeight: Double

    public init(
        showOnBottom: Bool = false,
        style: TabStyle = .text,
        sortOrder: SortOrder = .folderOrder,
        customOrder: [Int32] = [],
        hideTabs: Bool = false,
        hideOnScroll: Bool = false,
        changeOnSwipe: Bool = true,
        infiniteSwipe: Bool = false,
        mergeGroupsAndSupergroups: Bool = false,
        tabHeight: Double = 44
    ) {
        self.showOnBottom = showOnBottom
        self.style = style
        self.sortOrder = sortOrder
        self.customOrder = customOrder
        self.hideTabs = hideTabs
        self.hideOnScroll = hideOnScroll
        self.changeOnSwipe = changeOnSwipe
        self.infiniteSwipe = infiniteSwipe
        self.mergeGroupsAndSupergroups = mergeGroupsAndSupergroups
        self.tabHeight = tabHeight
    }

    public static let `default` = SGFolderTabSettings()
}

/// UserDefaults-backed store for `SGFolderTabSettings`.
///
/// Reads/writes the unified `SGSimpleSettings` `folderTabs*` keys (see
/// the header note). Values are read fresh on every access — no cache —
/// so a settings-row change takes effect on the next chat-list rebuild
/// without a relaunch (the old cache had no invalidation, audit D10-02).
/// Missing keys fall back to the registered `SGSimpleSettings` defaults
/// (changeOnSwipe/tabHeight need explicit fallbacks: their defaults are
/// not the `bool(forKey:)`/`double(forKey:)` zero values).
public final class SGFolderTabSettingsStore {
    public static let shared = SGFolderTabSettingsStore()

    private enum Key: String {
        case showOnBottom = "folderTabsShowOnBottom"
        case style = "folderTabsStyle"
        case sortOrder = "folderTabsSortOrder"
        case customOrder = "folderTabsCustomOrder"
        case hideTabs = "folderTabsHideTabs"
        case hideOnScroll = "folderTabsHideOnScroll"
        case changeOnSwipe = "folderTabsChangeOnSwipe"
        case infiniteSwipe = "folderTabsInfiniteSwipe"
        case mergeGroupsAndSupergroups = "folderTabsMergeGroupsAndSupergroups"
        case tabHeight = "folderTabsHeight"
    }

    private let userDefaults: UserDefaults

    public init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
    }

    public var settings: SGFolderTabSettings {
        get {
            return SGFolderTabSettings(
                showOnBottom: self.userDefaults.bool(forKey: Key.showOnBottom.rawValue),
                style: SGFolderTabSettings.TabStyle(rawValue: self.userDefaults.string(forKey: Key.style.rawValue) ?? "") ?? .text,
                sortOrder: SGFolderTabSettings.SortOrder(rawValue: self.userDefaults.string(forKey: Key.sortOrder.rawValue) ?? "") ?? .folderOrder,
                // Unified key is [String] (SGSimpleSettings/backup);
                // non-numeric tokens are ignored.
                customOrder: (self.userDefaults.array(forKey: Key.customOrder.rawValue) as? [String])?.compactMap { Int32($0) } ?? [],
                hideTabs: self.userDefaults.bool(forKey: Key.hideTabs.rawValue),
                hideOnScroll: self.userDefaults.bool(forKey: Key.hideOnScroll.rawValue),
                // changeOnSwipe defaults to true, so a missing key must read
                // true, not the `bool(forKey:)` default of false.
                changeOnSwipe: self.userDefaults.object(forKey: Key.changeOnSwipe.rawValue) == nil ? true : self.userDefaults.bool(forKey: Key.changeOnSwipe.rawValue),
                infiniteSwipe: self.userDefaults.bool(forKey: Key.infiniteSwipe.rawValue),
                mergeGroupsAndSupergroups: self.userDefaults.bool(forKey: Key.mergeGroupsAndSupergroups.rawValue),
                tabHeight: self.userDefaults.object(forKey: Key.tabHeight.rawValue) == nil ? 44 : self.userDefaults.double(forKey: Key.tabHeight.rawValue)
            )
        }
        set {
            self.userDefaults.set(newValue.showOnBottom, forKey: Key.showOnBottom.rawValue)
            self.userDefaults.set(newValue.style.rawValue, forKey: Key.style.rawValue)
            self.userDefaults.set(newValue.sortOrder.rawValue, forKey: Key.sortOrder.rawValue)
            self.userDefaults.set(newValue.customOrder.map { String($0) }, forKey: Key.customOrder.rawValue)
            self.userDefaults.set(newValue.hideTabs, forKey: Key.hideTabs.rawValue)
            self.userDefaults.set(newValue.hideOnScroll, forKey: Key.hideOnScroll.rawValue)
            self.userDefaults.set(newValue.changeOnSwipe, forKey: Key.changeOnSwipe.rawValue)
            self.userDefaults.set(newValue.infiniteSwipe, forKey: Key.infiniteSwipe.rawValue)
            self.userDefaults.set(newValue.mergeGroupsAndSupergroups, forKey: Key.mergeGroupsAndSupergroups.rawValue)
            self.userDefaults.set(newValue.tabHeight, forKey: Key.tabHeight.rawValue)
        }
    }

    public func resetToDefaults() {
        for key in [Key.showOnBottom, .style, .sortOrder, .customOrder, .hideTabs, .hideOnScroll, .changeOnSwipe, .infiniteSwipe, .mergeGroupsAndSupergroups, .tabHeight] {
            self.userDefaults.removeObject(forKey: key.rawValue)
        }
    }
}
