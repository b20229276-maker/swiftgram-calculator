import Foundation

/// Chat-list / dialog tools ported from TurboTel (§3.4 "Chat-list /
/// dialog tools" in `APK_FEATURE_INVENTORY.md`).
///
/// Stock-status audit (verified by grep on 2026-12-07; see
/// `analysis/patches/w15-report.md` for the full table):
///
/// ALREADY IN STOCK — helpers below only wrap the existing engine call
/// so the wiring stays one line; do NOT add a second implementation:
/// - Mute / unmute a single dialog: `chatContextMenuItems` in
///   `submodules/ChatListUI/Sources/ChatContextMenus.swift`
///   (`togglePeerMuted`), plus swipe reveal options in
///   `ChatListItem.swift`.
/// - Mute / unmute all in a folder: `ChatListController.swift`
///   (`updateMultiplePeerMuteSettings`, `ChatList_ContextMuteAll`).
/// - Mark as read / unread: `chatContextMenuItems`
///   (`togglePeersUnreadMarkInteractively`).
/// - Pin / unpin, archive / unarchive, delete, add to contacts: same file.
/// - Unread-only filtering: folder data `excludeRead`
///   (`ChatListFiltering.swift:219`) and stock's derived `.unread`
///   classification (`chatListFilterType`, `ChatListFilterPreset-
///   Controller.swift:1015-1023` — R5: no `.unread` folder kind exists).
/// - Unread counts: `EngineTotalReadCounters.count(for:in:with:)`
///   (`MessagesData.swift`) over `ChatListTotalUnreadState`.
///
/// NEW (no stock equivalent in the dialog-row context menu):
/// - Go to Profile (`SGGoToProfileRequest`): stock has it only in the
///   *story header* menu (`StoryFeed_ContextOpenProfile`), not in the
///   dialog-row menu. The wiring patch adds it to `chatContextMenuItems`.
/// - User Media (`SGUserMediaRequest`): `makePeerSharedMediaController`
///   exists but is not offered from the dialog-row menu.
/// - Messages from This User (`SGUserMessagesRequest`): per-peer message
///   search via `ChatSearchDomain.member` exists in-chat, but there is
///   no dialog-row entry point.
/// - Go to Message (`SGGoToMessageRequest`): in-chat scrolling to a
///   message exists (`scrollToMessage`), but there is no chat-list action
///   that opens a chat at a specific message; the wiring patch uses
///   `navigateToChatController` with `ChatControllerSubject` message id.
///
/// All identifiers here are plain `Int64`/`Int32` values (engine
/// `EnginePeer.Id` / `EngineMessage.Id` components) so this module stays
/// dependency-free; the wiring patches map them to engine types.

// MARK: - Mute / unmute

/// The mute interval values stock uses, centralised so the two call
/// sites agree. Evidence:
/// - Mute: `ChatController.swift:6494`
///   `updatePeerMuteSetting(..., muteInterval: Int32.max)`;
///   `ChatControllerSideList.swift:351` `muteInterval: isMuted ? 0 : Int32.max`.
/// - Unmute: `updatePeerMuteSetting(..., muteInterval: 0)` and, for
///   forum topics, `muteInterval: nil` (`ChatController.swift:6370`).
///   `0` is used here for dialogs: it is what the dialog mute toggle
///   uses, and it keeps the value explicit instead of relying on the
///   `nil` = "default" interpretation.
///   (R5, 2026-12-07: the first draft cited `ChatListSideList.swift:351`
///   — that file does not exist; the call is in
///   `ChatControllerSideList.swift:351` — and `ChatContextMenus.swift:320`
///   for the nil interval, which is unrelated code; the nil call is at
///   `ChatController.swift:6370`.)
public enum SGMuteInterval {
    /// Mute forever.
    public static let muted: Int32 = Int32.max
    /// Unmute.
    public static let unmuted: Int32 = 0
}

/// A request to mute or unmute one dialog (peer), or all dialogs in a
/// folder. The wiring patch executes it with
/// `context.engine.peers.updatePeerMuteSetting(peerId:threadId:muteInterval:)`
/// for one dialog, or `updateMultiplePeerMuteSettings(peerIds:muted:)`
/// for a folder (stock: `ChatListController.swift:1275`).
public struct SGMuteDialogRequest: Equatable {
    /// Peer id (raw `Int64`; the wiring patch builds `EnginePeer.Id`).
    public var peerId: Int64
    /// `true` to mute, `false` to unmute.
    public var muted: Bool
    /// Forum thread id, if the target is a forum topic rather than a
    /// whole peer. `nil` for ordinary dialogs.
    public var threadId: Int64?

    public init(peerId: Int64, muted: Bool, threadId: Int64? = nil) {
        self.peerId = peerId
        self.muted = muted
        self.threadId = threadId
    }

    /// The `muteInterval` to pass to `updatePeerMuteSetting`.
    public var muteInterval: Int32 {
        return muted ? SGMuteInterval.muted : SGMuteInterval.unmuted
    }

    /// The inverse request (the toggle action).
    public func toggled() -> SGMuteDialogRequest {
        return SGMuteDialogRequest(peerId: peerId, muted: !muted, threadId: threadId)
    }
}

// MARK: - Unread-only filter

/// The unread-only view of the chat list.
///
/// Stock already supports this as folder data: `ChatListFilter` data
/// has `excludeRead` (`ChatListFiltering.swift:219`). R5 CORRECTION
/// (2026-12-07): the first draft said stock folder types "include
/// `.unread`". There is NO `.unread` folder kind — `ChatListFilter` has
/// only `.allChats` and `.filter(...)`. What exists is a derived
/// classification: stock's `chatListFilterType` helper
/// (`ChatListFilterPresetController.swift:1015-1023`) returns
/// `.unread` for a folder whose data has `categories == .all` and
/// `excludeRead == true`. "Unread folder" below always means such a
/// folder, not a distinct stock type. What is missing is a one-tap
/// "Unread Only" toggle on the main (All Chats) list. This spec is what
/// the wiring patch applies — either by creating/selecting a folder
/// whose data has `excludeRead = true`, or by applying a transient
/// filter to the current list — using `updateChatListFiltersInteractively`
/// (the same API the Add/Remove-from-folder menu items use).
public struct SGUnreadOnlyFilter: Equatable {
    /// Only dialogs with unread messages are shown.
    /// Maps to `ChatListFilter` data `excludeRead = true`.
    public var unreadOnly: Bool
    /// Also hide muted dialogs from the unread-only view.
    /// Maps to folder data `excludeMuted`.
    public var excludeMuted: Bool
    /// Also hide archived dialogs from the unread-only view.
    /// Maps to folder data `excludeArchived`.
    public var excludeArchived: Bool

    public static let defaultFilter = SGUnreadOnlyFilter(
        unreadOnly: true,
        excludeMuted: false,
        excludeArchived: true
    )

    public init(unreadOnly: Bool = true, excludeMuted: Bool = false, excludeArchived: Bool = true) {
        self.unreadOnly = unreadOnly
        self.excludeMuted = excludeMuted
        self.excludeArchived = excludeArchived
    }

    /// The folder-data flags this filter implies. The wiring patch
    /// writes these into the `ChatListFilter` data it creates/updates.
    public var folderDataFlags: (excludeRead: Bool, excludeMuted: Bool, excludeArchived: Bool) {
        return (excludeRead: unreadOnly, excludeMuted: excludeMuted, excludeArchived: excludeArchived)
    }
}

// MARK: - Unread counts

/// Unread dialog/message counts for the chat list, including the
/// "Count Only Unmuted" variant (Android: ARSC "Count Unread
/// Dialogs/Messages", "Count Only Unmuted").
///
/// Stock engine semantics, verified in
/// `submodules/Postbox/Sources/ChatListIndexTable.swift:770-772`:
/// - The **raw / absolute** counters count every unread dialog/message.
/// - The **filtered** counters count only peers that are NOT removed
///   from the total unread count (`resolvedIsRemovedFromTotalUnreadCount`
///   — i.e. muted peers, and peers the user excluded). "Count Only
///   Unmuted" is therefore exactly the **filtered** category.
/// - `PeerSummaryCounterTags` are peer-*type* tags (contact / non-contact
///   / group / bot / channel), not mute tags; they select *which kinds*
///   of dialogs are counted, not whether muted ones are included.
///
/// The wiring patch fills this struct from
/// `EngineTotalReadCounters.count(for:in:with:)`:
/// dialogs = `.count(for: category, in: .chats, with: .all)`,
/// messages = `.count(for: category, in: .messages, with: .all)`.
public struct SGUnreadCounts: Equatable {
    /// Unread dialogs, all peers (raw/absolute category).
    public var unreadDialogs: Int32
    /// Unread messages, all peers (raw/absolute category).
    public var unreadMessages: Int32
    /// Unread dialogs, only peers not removed from the total count
    /// (filtered category = "count only unmuted").
    public var unreadDialogsUnmutedOnly: Int32
    /// Unread messages, only peers not removed from the total count
    /// (filtered category = "count only unmuted").
    public var unreadMessagesUnmutedOnly: Int32

    public init(
        unreadDialogs: Int32,
        unreadMessages: Int32,
        unreadDialogsUnmutedOnly: Int32,
        unreadMessagesUnmutedOnly: Int32
    ) {
        self.unreadDialogs = unreadDialogs
        self.unreadMessages = unreadMessages
        self.unreadDialogsUnmutedOnly = unreadDialogsUnmutedOnly
        self.unreadMessagesUnmutedOnly = unreadMessagesUnmutedOnly
    }

    public static let zero = SGUnreadCounts(
        unreadDialogs: 0,
        unreadMessages: 0,
        unreadDialogsUnmutedOnly: 0,
        unreadMessagesUnmutedOnly: 0
    )

    /// Builds the counts from the four engine counter reads. The
    /// argument order mirrors `EngineTotalReadCounters.count(for:in:)`.
    public static func fromEngineCounts(
        rawDialogs: Int32,
        rawMessages: Int32,
        filteredDialogs: Int32,
        filteredMessages: Int32
    ) -> SGUnreadCounts {
        return SGUnreadCounts(
            unreadDialogs: rawDialogs,
            unreadMessages: rawMessages,
            unreadDialogsUnmutedOnly: filteredDialogs,
            unreadMessagesUnmutedOnly: filteredMessages
        )
    }

    /// Dialogs count, honouring the "Count Only Unmuted" option.
    public func dialogs(countOnlyUnmuted: Bool) -> Int32 {
        return countOnlyUnmuted ? unreadDialogsUnmutedOnly : unreadDialogs
    }

    /// Messages count, honouring the "Count Only Unmuted" option.
    public func messages(countOnlyUnmuted: Bool) -> Int32 {
        return countOnlyUnmuted ? unreadMessagesUnmutedOnly : unreadMessages
    }
}

// MARK: - Navigation actions (new in the dialog-row menu)

/// Stock status of each chat-list action, so the wiring patch (and the
/// report) never re-implements something stock already does.
public enum SGChatListActionStockStatus: Equatable {
    /// Already present in the dialog-row context menu
    /// (`chatContextMenuItems`); no patch needed.
    case existsInDialogMenu
    /// Exists elsewhere in stock (named location), but not in the
    /// dialog-row context menu; the patch only adds the menu entry.
    case existsElsewhere(location: String)
    /// No stock equivalent; the patch adds the action and its wiring.
    case newAction
}

/// The dialog-row actions in scope for this worker, with their stock
/// status. Actions marked `.existsInDialogMenu` must NOT be re-added.
public enum SGChatListAction: Equatable {
    case muteDialog
    case unmuteDialog
    case muteAllInFolder
    case unmuteAllInFolder
    case markAsRead
    case markAsUnread
    case pinDialog
    case archiveDialog
    case deleteDialog
    case addToContacts
    case goToProfile
    case openUserMedia
    case searchUserMessages
    case goToMessage

    public var stockStatus: SGChatListActionStockStatus {
        switch self {
        case .muteDialog, .unmuteDialog:
            return .existsInDialogMenu
        case .muteAllInFolder, .unmuteAllInFolder:
            // Folder long-press menu, ChatListController.swift:1265.
            return .existsElsewhere(location: "Folder long-press menu (ChatListController)")
        case .markAsRead, .markAsUnread:
            return .existsInDialogMenu
        case .pinDialog, .archiveDialog, .deleteDialog, .addToContacts:
            return .existsInDialogMenu
        case .goToProfile:
            // Only in the story-header menu (StoryFeed_ContextOpenProfile).
            return .existsElsewhere(location: "Story header menu (ChatListController, StoryFeed_ContextOpenProfile)")
        case .openUserMedia:
            // makePeerSharedMediaController exists (SharedAccountContext)
            // but is not offered from the dialog-row menu.
            return .existsElsewhere(location: "SharedAccountContext.makePeerSharedMediaController (no dialog-menu entry)")
        case .searchUserMessages:
            // ChatSearchDomain.member exists for in-chat search; no
            // dialog-row entry point.
            return .existsElsewhere(location: "In-chat search (ChatSearchDomain.member)")
        case .goToMessage:
            // In-chat scrollToMessage exists; no chat-list action opens
            // a chat at a specific message.
            return .newAction
        }
    }

    /// `true` when the wiring patch has to add a dialog-row menu entry.
    public var needsDialogMenuEntry: Bool {
        switch stockStatus {
        case .existsInDialogMenu:
            return false
        case .existsElsewhere, .newAction:
            return true
        }
    }
}

/// Open a peer's profile. Wiring: `makePeerInfoController(context:peer:
/// mode: .generic, ...)` then push — the same call the story-header
/// menu uses (`ChatListController.swift`, `StoryFeed_ContextOpenProfile`).
public struct SGGoToProfileRequest: Equatable {
    public var peerId: Int64
    public init(peerId: Int64) {
        self.peerId = peerId
    }
}

/// Open a peer's shared media. Wiring: `makePeerSharedMediaController(
/// context:peerId:)` then push. Note: that factory currently returns
/// `nil` in `SharedAccountContext.swift:2529` (stub); the patch notes
/// this and the Mac verification step must confirm what it returns in
/// the real app before the menu entry is enabled.
public struct SGUserMediaRequest: Equatable {
    public var peerId: Int64
    public init(peerId: Int64) {
        self.peerId = peerId
    }
}

/// Open the in-chat search scoped to messages from one member.
/// Wiring: open the chat, then activate message search with
/// `ChatSearchDomain.member(peer)` (`AccountContext.swift:485`).
/// Only meaningful for group / channel peers; for a 1:1 chat the
/// equivalent is plain in-chat search, so the patch hides the entry
/// for non-group peers.
public struct SGUserMessagesRequest: Equatable {
    public var peerId: Int64
    /// Raw peer namespace/id of the member, for `ChatSearchDomain.member`.
    public var memberPeerNamespace: Int32
    public var memberPeerId: Int64

    public init(peerId: Int64, memberPeerNamespace: Int32, memberPeerId: Int64) {
        self.peerId = peerId
        self.memberPeerNamespace = memberPeerNamespace
        self.memberPeerId = memberPeerId
    }
}

/// Open a chat scrolled to a specific message. Wiring:
/// `navigateToChatController` with a `ChatControllerSubject` carrying
/// the message id (`.message` / `MessageSubject.id`), falling back to
/// opening the chat and calling the chat controller's `scrollToMessage`
/// path (`ChatController.swift:5776`) once it is ready.
public struct SGGoToMessageRequest: Equatable {
    public var peerId: Int64
    /// Message id within the peer (raw `Int32` id component).
    public var messageId: Int32
    /// Forum thread id, if the message lives in a forum topic.
    public var threadId: Int64?

    public init(peerId: Int64, messageId: Int32, threadId: Int64? = nil) {
        self.peerId = peerId
        self.messageId = messageId
        self.threadId = threadId
    }
}
