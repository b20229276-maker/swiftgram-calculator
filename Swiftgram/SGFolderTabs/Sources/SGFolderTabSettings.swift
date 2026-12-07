import Foundation

/// Folder-tab settings — the iOS port of Android TurboTel "Tabs Settings"
/// (ARSC 0x7f10292e: 'Tabs Settings', 'Show Tabs on Bottom', 'Tabs Style',
/// 'Icon Tabs', 'Sort Tabs', 'Change Tabs on Swipe', 'Hide Tabs',
/// 'Hide Tabs on Scroll', 'Infinite Swipe Among Tabs',
/// 'Merge groups and supergroups tabs', 'Tabs height').
///
/// Storage: plain `UserDefaults` keys under `sg.folderTabs.*`, owned by this
/// module. This struct is the *model* of the settings only. The actual
/// `SGSimpleSettings` properties (Worker 3's file) are proposed separately in
/// `analysis/patches/w14-settings-proposal-for-w3.patch.txt` — this module
/// deliberately does NOT touch `SGSimpleSettings`, so the two can be wired
/// together later by mapping these keys onto `SGSimpleSettings` properties
/// (or by letting the settings UI read/write this store directly).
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
/// Key namespace `sg.folderTabs.*`. Kept separate from `SGSimpleSettings`
/// on purpose: this module must not depend on Worker 3's file, and the keys
/// can be adopted verbatim there later. Values are cached in memory after
/// the first read; `resetToDefaults()` clears the stored keys.
public final class SGFolderTabSettingsStore {
    public static let shared = SGFolderTabSettingsStore()

    private enum Key: String {
        case showOnBottom = "sg.folderTabs.showOnBottom"
        case style = "sg.folderTabs.style"
        case sortOrder = "sg.folderTabs.sortOrder"
        case customOrder = "sg.folderTabs.customOrder"
        case hideTabs = "sg.folderTabs.hideTabs"
        case hideOnScroll = "sg.folderTabs.hideOnScroll"
        case changeOnSwipe = "sg.folderTabs.changeOnSwipe"
        case infiniteSwipe = "sg.folderTabs.infiniteSwipe"
        case mergeGroupsAndSupergroups = "sg.folderTabs.mergeGroupsAndSupergroups"
        case tabHeight = "sg.folderTabs.tabHeight"
    }

    private let userDefaults: UserDefaults
    private var cached: SGFolderTabSettings?

    public init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
    }

    public var settings: SGFolderTabSettings {
        get {
            if let cached = self.cached {
                return cached
            }
            let value = SGFolderTabSettings(
                showOnBottom: self.userDefaults.bool(forKey: Key.showOnBottom.rawValue),
                style: SGFolderTabSettings.TabStyle(rawValue: self.userDefaults.string(forKey: Key.style.rawValue) ?? "") ?? .text,
                sortOrder: SGFolderTabSettings.SortOrder(rawValue: self.userDefaults.string(forKey: Key.sortOrder.rawValue) ?? "") ?? .folderOrder,
                customOrder: (self.userDefaults.array(forKey: Key.customOrder.rawValue) as? [NSNumber])?.map { $0.int32Value } ?? [],
                hideTabs: self.userDefaults.bool(forKey: Key.hideTabs.rawValue),
                hideOnScroll: self.userDefaults.bool(forKey: Key.hideOnScroll.rawValue),
                // changeOnSwipe defaults to true, so a missing key must read
                // true, not the `bool(forKey:)` default of false.
                changeOnSwipe: self.userDefaults.object(forKey: Key.changeOnSwipe.rawValue) == nil ? true : self.userDefaults.bool(forKey: Key.changeOnSwipe.rawValue),
                infiniteSwipe: self.userDefaults.bool(forKey: Key.infiniteSwipe.rawValue),
                mergeGroupsAndSupergroups: self.userDefaults.bool(forKey: Key.mergeGroupsAndSupergroups.rawValue),
                tabHeight: self.userDefaults.object(forKey: Key.tabHeight.rawValue) == nil ? 44 : self.userDefaults.double(forKey: Key.tabHeight.rawValue)
            )
            self.cached = value
            return value
        }
        set {
            self.cached = newValue
            self.userDefaults.set(newValue.showOnBottom, forKey: Key.showOnBottom.rawValue)
            self.userDefaults.set(newValue.style.rawValue, forKey: Key.style.rawValue)
            self.userDefaults.set(newValue.sortOrder.rawValue, forKey: Key.sortOrder.rawValue)
            self.userDefaults.set(newValue.customOrder.map { NSNumber(value: $0) }, forKey: Key.customOrder.rawValue)
            self.userDefaults.set(newValue.hideTabs, forKey: Key.hideTabs.rawValue)
            self.userDefaults.set(newValue.hideOnScroll, forKey: Key.hideOnScroll.rawValue)
            self.userDefaults.set(newValue.changeOnSwipe, forKey: Key.changeOnSwipe.rawValue)
            self.userDefaults.set(newValue.infiniteSwipe, forKey: Key.infiniteSwipe.rawValue)
            self.userDefaults.set(newValue.mergeGroupsAndSupergroups, forKey: Key.mergeGroupsAndSupergroups.rawValue)
            self.userDefaults.set(newValue.tabHeight, forKey: Key.tabHeight.rawValue)
        }
    }

    public func resetToDefaults() {
        self.cached = nil
        for key in [Key.showOnBottom, .style, .sortOrder, .customOrder, .hideTabs, .hideOnScroll, .changeOnSwipe, .infiniteSwipe, .mergeGroupsAndSupergroups, .tabHeight] {
            self.userDefaults.removeObject(forKey: key.rawValue)
        }
    }
}
