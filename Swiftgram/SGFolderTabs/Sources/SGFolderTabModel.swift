import Foundation

/// Tab-bar model over the STOCK iOS folders.
///
/// Stock iOS already has folders (`ChatListFilter` in
/// `submodules/TelegramCore/Sources/TelegramEngine/Peers/ChatListFiltering.swift`:
/// `.allChats` plus `.filter(id:title:emoticon:data:)`) and already renders
/// them as a tab bar (`ChatListFilterTabContainerNode`, fed by
/// `ChatListFilterTabEntry` values built in
/// `submodules/ChatListUI/Sources/ChatListController.swift` ~line 4197).
/// TurboTel's "Tabs" are NOT a replacement for that: they are a custom tab
/// bar *over* the same folders, with extra presentation settings. This model
/// therefore never invents folders, never persists its own folder list, and
/// never talks to the network — it only transforms the stock folder list the
/// host hands it into an ordered, selectable tab list.
///
/// Host adapter contract (see the ChatListController patch proposal):
/// the host maps each stock `ChatListFilter` to an `SGFolderTab` via
/// `SGFolderTab(stockFilter:...)` — the mapping needs the folder's unread
/// count, which the host already computes when building
/// `ChatListFilterTabEntry` — and feeds the result to `SGFolderTabList`.
public struct SGFolderTab: Equatable, Hashable {
    /// What kind of tab this is. `.unread` is a VIRTUAL tab: stock iOS has
    /// no "Unread" folder (`ChatListFilter` has no unread-only case), so the
    /// host can only offer it if it can compute the unread membership
    /// itself (see the missing-seam note in w14-report.md). It is included
    /// in the model because Android TurboTel exposes an Unread tab, but it
    /// must stay absent from the list until the host can back it.
    public enum Kind: Equatable, Hashable {
        /// Stock `.allChats` (id 0).
        case all
        /// Virtual unread-only tab. R5 CORRECTION (2026-12-07): the
        /// first draft said stock has no unread-only folder to back
        /// this. That is true of `ChatListFilter` (no unread-only
        /// case), but the membership IS definable in stock terms: a
        /// folder whose data has `categories == .all` and
        /// `excludeRead == true` classifies as `.unread` in stock's
        /// own helper `chatListFilterType` (ChatListFilterPreset-
        /// Controller.swift:1015-1023), and Worker 15's unread-only
        /// toggle uses exactly that folder mechanism. So the tab can
        /// be backed by selecting/creating such a folder — what is
        /// missing is only the tab entry + selection UX, not the
        /// membership definition. Keep it host-gated until the host
        /// wires that folder; do not invent a new filter kind.
        case unread
        /// A stock user folder. `categories` is the folder's peer-category
        /// set as classified by the host from `ChatListFilterData
        /// .categories` — EXCEPT "supergroups": R5 CORRECTION, stock
        /// `ChatListFilterPeerCategories` (ChatListFiltering.swift:8-25)
        /// is an OptionSet of contacts / nonContacts / groups /
        /// channels / bots ONLY. There is NO supergroups member — the
        /// Telegram folder flag for groups covers groups AND
        /// supergroups together. A host can therefore NEVER produce
        /// "supergroups" from `categories` alone; to tell a
        /// groups-only folder from a supergroups-only one it must
        /// inspect the folder's included peers and check each peer's
        /// type (plain group vs supergroup channel). The strings in
        /// this set are host-supplied classification labels, not
        /// stock values; "supergroups" is only meaningful when the
        /// host did that peer inspection. Empty means "unknown /
        /// mixed" and never merges.
        case folder(categories: Set<String>)
    }

    /// Folder id: 0 for All, the stock filter id for a folder, -1 for the
    /// virtual Unread tab (matches Android's use of sentinel ids; stock
    /// filter ids are >= 1, so -1 can never collide).
    public var id: Int32
    public var title: String
    /// Folder emoticon (stock `ChatListFilter` emoticon), used for icon tabs.
    /// Nil for All / Unread.
    public var emoticon: String?
    public var kind: Kind
    public var unreadCount: Int
    public var hasUnmutedUnread: Bool

    public init(id: Int32, title: String, emoticon: String? = nil, kind: Kind, unreadCount: Int = 0, hasUnmutedUnread: Bool = false) {
        self.id = id
        self.title = title
        self.emoticon = emoticon
        self.kind = kind
        self.unreadCount = unreadCount
        self.hasUnmutedUnread = hasUnmutedUnread
    }

    /// Display title for an icon tab: the emoticon if present, else the
    /// first character of the title (Android icon tabs fall back to an
    /// initial the same way). Returns nil when there is nothing to show.
    public var iconText: String? {
        if let emoticon = self.emoticon, !emoticon.isEmpty {
            return emoticon
        }
        return self.title.first.map { String($0) }
    }
}

/// An ordered, selectable list of folder tabs, derived from the stock folder
/// list plus `SGFolderTabSettings`. Pure value semantics: the host rebuilds
/// it whenever the stock filters or the settings change, and diffs it
/// against the previous value to decide whether the tab bar needs updating.
public struct SGFolderTabList: Equatable {
    public var tabs: [SGFolderTab]
    /// Id of the selected tab (0 = All). Always one of `tabs[].id` when
    /// `tabs` is non-empty; `-2` (none) only for an empty list.
    public var selectedId: Int32

    public init(tabs: [SGFolderTab], selectedId: Int32) {
        self.tabs = tabs
        self.selectedId = tabs.contains(where: { $0.id == selectedId }) ? selectedId : (tabs.first?.id ?? -2)
    }

    /// Builds the tab list from stock folders.
    ///
    /// - Parameters:
    ///   - folders: stock folders in stock order, All first (id 0). The host
    ///     builds these from `[ChatListFilter]`; do NOT pass a virtual
    ///     Unread tab unless the host backs it (see `SGFolderTab.Kind.unread`).
    ///   - settings: tab presentation settings.
    ///   - selectedId: the folder the chat list is currently showing.
    /// - Returns: the ordered tab list with a valid selection. Applying
    ///   `mergeGroupsAndSupergroups` drops the merged-away tab; if it was
    ///   selected, selection falls back to the merged tab, then to All.
    public static func build(folders: [SGFolderTab], settings: SGFolderTabSettings, selectedId: Int32) -> SGFolderTabList {
        var tabs = folders

        if settings.mergeGroupsAndSupergroups {
            tabs = mergedGroupsTabs(tabs)
        }

        switch settings.sortOrder {
        case .folderOrder:
            break
        case .alphabetical:
            // All stays first (stock behaviour); the rest sort by title.
            let head = tabs.prefix(while: { $0.kind == .all })
            let rest = tabs.dropFirst(head.count).sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
            tabs = Array(head) + rest
        case .unreadFirst:
            let head = tabs.prefix(while: { $0.kind == .all })
            let rest = tabs.dropFirst(head.count).sorted { $0.unreadCount > $1.unreadCount }
            tabs = Array(head) + rest
        case .custom:
            var order: [Int32: Int] = [:]
            for (index, id) in settings.customOrder.enumerated() {
                order[id] = index
            }
            tabs = tabs.sorted { a, b in
                let ia = order[a.id] ?? Int.max
                let ib = order[b.id] ?? Int.max
                if ia != ib {
                    return ia < ib
                }
                // Stable fallback: keep stock relative order for unlisted ids.
                return false
            }
        }

        var resolvedSelected = selectedId
        if !tabs.contains(where: { $0.id == selectedId }) {
            // The selected tab was merged away or deleted: fall back to the
            // merged Groups tab if the selection was a groups/supergroups
            // folder, else to All.
            if settings.mergeGroupsAndSupergroups, let merged = tabs.first(where: { tab in
                if case .folder(let categories) = tab.kind {
                    return categories == ["groups", "supergroups"]
                }
                return false
            }) {
                resolvedSelected = merged.id
            } else {
                resolvedSelected = tabs.first?.id ?? -2
            }
        }
        return SGFolderTabList(tabs: tabs, selectedId: resolvedSelected)
    }

    /// Merges a groups-only tab and a supergroups-only tab into one tab
    /// titled "Groups", keeping the lower stock id and summing unread
    /// counts. Returns the input unchanged unless exactly one of each is
    /// present. (Android "Merge groups and supergroups tabs".)
    /// R5 NOTE: this is pure over the host-supplied classification —
    /// the function itself is correct, but the host CANNOT derive the
    /// "supergroups" label from `ChatListFilterData.categories` (stock
    /// has no supergroups category; see `Kind.folder`). Until the host
    /// classifies by inspecting included peer types, this rule silently
    /// never fires. That is safe (no wrong merge) but dead; do not
    /// present the merge toggle as working until the host does the
    /// peer-type classification.
    public static func mergedGroupsTabs(_ tabs: [SGFolderTab]) -> [SGFolderTab] {
        func isGroupsOnly(_ tab: SGFolderTab) -> Bool {
            if case .folder(let categories) = tab.kind {
                return categories == ["groups"]
            }
            return false
        }
        func isSupergroupsOnly(_ tab: SGFolderTab) -> Bool {
            if case .folder(let categories) = tab.kind {
                return categories == ["supergroups"]
            }
            return false
        }
        guard let groupsIndex = tabs.firstIndex(where: isGroupsOnly),
              let supergroupsIndex = tabs.firstIndex(where: isSupergroupsOnly),
              groupsIndex != supergroupsIndex else {
            return tabs
        }
        var result = tabs
        let groups = result[groupsIndex]
        let supergroups = result[supergroupsIndex]
        let merged = SGFolderTab(
            id: min(groups.id, supergroups.id),
            title: "Groups",
            emoticon: groups.emoticon ?? supergroups.emoticon,
            kind: .folder(categories: ["groups", "supergroups"]),
            unreadCount: groups.unreadCount + supergroups.unreadCount,
            hasUnmutedUnread: groups.hasUnmutedUnread || supergroups.hasUnmutedUnread
        )
        // Remove the later index first so the earlier stays valid.
        let first = min(groupsIndex, supergroupsIndex)
        let second = max(groupsIndex, supergroupsIndex)
        result.remove(at: second)
        result.remove(at: first)
        result.insert(merged, at: first)
        return result
    }

    /// The tab after `current` in swipe order, or nil when `current` is the
    /// last tab and `infinite` is false. With `infinite` true, wraps to the
    /// first tab (Android "Infinite Swipe Among Tabs").
    public func tab(after current: Int32, infinite: Bool) -> SGFolderTab? {
        guard let index = self.tabs.firstIndex(where: { $0.id == current }) else {
            return nil
        }
        let next = index + 1
        if next < self.tabs.count {
            return self.tabs[next]
        }
        return infinite ? self.tabs.first : nil
    }

    /// The tab before `current`, or nil when `current` is the first tab and
    /// `infinite` is false. With `infinite` true, wraps to the last tab.
    public func tab(before current: Int32, infinite: Bool) -> SGFolderTab? {
        guard let index = self.tabs.firstIndex(where: { $0.id == current }) else {
            return nil
        }
        if index > 0 {
            return self.tabs[index - 1]
        }
        return infinite ? self.tabs.last : nil
    }

    /// Swipe handling for "Change Tabs on Swipe": given a horizontal swipe
    /// direction on the chat list, returns the tab to select, or nil when
    /// the swipe should do nothing (swipe disabled, at the end without
    /// infinite swipe, or unknown current tab).
    public func tab(forSwipe direction: SGFolderTabSwipeDirection, settings: SGFolderTabSettings) -> SGFolderTab? {
        guard settings.changeOnSwipe else {
            return nil
        }
        switch direction {
        case .left:
            return self.tab(after: self.selectedId, infinite: settings.infiniteSwipe)
        case .right:
            return self.tab(before: self.selectedId, infinite: settings.infiniteSwipe)
        }
    }
}

public enum SGFolderTabSwipeDirection {
    /// Swipe left: move to the next tab (left-to-right locales).
    case left
    /// Swipe right: move to the previous tab.
    case right
}

/// Hide-on-scroll state machine (Android "Hide Tabs on Scroll").
///
/// The host feeds chat-list scroll deltas; the controller decides whether
/// the tab bar should be hidden. Rules, matching Android's behaviour:
/// scrolling down past `hideThreshold` hides, scrolling up past the
/// threshold (or reaching the top) shows, small jitter does neither. The
/// bar never hides while `settings.hideOnScroll` is off or `hideTabs` is
/// on (already hidden — nothing to animate). Pure logic, no UIKit: the host
/// owns the animation.
public struct SGTabVisibilityController {
    /// Accumulated scroll distance (points) in the current direction before
    /// the visibility flips.
    public var hideThreshold: Double = 24
    public private(set) var isHidden: Bool = false

    private var accumulatedDown: Double = 0
    private var accumulatedUp: Double = 0

    public init(hideThreshold: Double = 24) {
        self.hideThreshold = hideThreshold
    }

    /// Feed a scroll delta: positive = content moved up (user scrolled
    /// down), negative = user scrolled up. Returns the new hidden state.
    /// `isAtTop` forces visible (the bar must be reachable at the top).
    public mutating func update(scrollDelta: Double, isAtTop: Bool, settings: SGFolderTabSettings) -> Bool {
        guard settings.hideOnScroll, !settings.hideTabs else {
            self.isHidden = false
            self.accumulatedDown = 0
            self.accumulatedUp = 0
            return false
        }
        if isAtTop {
            self.isHidden = false
            self.accumulatedDown = 0
            self.accumulatedUp = 0
            return false
        }
        if scrollDelta > 0 {
            self.accumulatedDown += scrollDelta
            self.accumulatedUp = 0
            if self.accumulatedDown >= self.hideThreshold {
                self.isHidden = true
            }
        } else if scrollDelta < 0 {
            self.accumulatedUp += -scrollDelta
            self.accumulatedDown = 0
            if self.accumulatedUp >= self.hideThreshold {
                self.isHidden = false
            }
        }
        return self.isHidden
    }

    public mutating func reset() {
        self.isHidden = false
        self.accumulatedDown = 0
        self.accumulatedUp = 0
    }
}
