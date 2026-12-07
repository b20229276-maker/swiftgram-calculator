import Foundation
import SGAppGroupIdentifier

/// View-layer filtering of hidden chats (Android §3.2 H1, H5, H6).
///
/// This file contains **no UI and no storage access of its own**: every
/// function takes either a `HiddenChatStore` or an explicit `Set<Int64>` of
/// hidden peer-id values (`PeerId.toInt64()`). That makes the rules unit
/// testable without an account, and makes the single invariant auditable:
///
/// **A hidden chat must never be resurrected into a user-visible list.**
/// Every list that can surface a dialog — main chat list, archive, global
/// search, local peer search, share sheet, widgets — must pass through one
/// of the `filter…` functions below. The *only* context that shows hidden
/// chats is `.hiddenList`: the passcode-gated hidden-chats screen itself
/// (Worker 9), which is the one place the user has already authenticated.
///
/// Hiding is view-layer only: nothing here deletes messages, touches
/// Postbox, or changes sync. Unhiding restores the chat instantly.
public enum HiddenChatFilter {

    /// Where a dialog list is being shown. Decides whether hidden chats are
    /// filtered out. `.hiddenList` is the sole exception and must only be
    /// used behind the passcode gate.
    public enum VisibilityContext {
        /// Main chat list, archive, folders, widgets: hidden chats never appear.
        case mainList
        /// Global / local search results: hidden chats never appear, and
        /// neither do messages *inside* a hidden chat (H1: "not Accessible
        /// without entering a password" — a message result would leak the
        /// chat's existence and content).
        case search
        /// Forward / share sheet: hidden chats never appear unless the user
        /// opted in with `showHiddenChatsInShareList` (H5, default off).
        case shareSheet
        /// The passcode-gated hidden-chats screen itself (Worker 9). The
        /// only context that shows hidden chats.
        case hiddenList
    }

    /// The H5 opt-in flag (ARSC `0x7f1015c3` "Show Hidden Chats in Share
    /// List", `0x7f1015c4` "Hidden chats will be visible in direct
    /// forward"). **Default off.** Stored per account in the app-group
    /// defaults so the Share extension reads the same value as the app.
    /// Worker 3 owns the settings UI for this flag; this is only the
    /// storage accessor (same pattern as `HiddenChatStore.key`).
    public static func keyForShowHiddenChatsInShareList(accountId: Int64) -> String {
        return "sgShowHiddenChatsInShareList.\(accountId)"
    }

    public static func showHiddenChatsInShareList(accountId: Int64, userDefaults: UserDefaults? = nil) -> Bool {
        let defaults = userDefaults ?? UserDefaults(suiteName: sgAppGroupIdentifier()) ?? .standard
        return defaults.bool(forKey: keyForShowHiddenChatsInShareList(accountId: accountId))
    }

    public static func setShowHiddenChatsInShareList(_ value: Bool, accountId: Int64, userDefaults: UserDefaults? = nil) {
        let defaults = userDefaults ?? UserDefaults(suiteName: sgAppGroupIdentifier()) ?? .standard
        defaults.set(value, forKey: keyForShowHiddenChatsInShareList(accountId: accountId))
    }

    // MARK: - Single-dialog rule

    /// True when this dialog may be shown in the given context.
    public static func isDialogVisible(peerIdValue: Int64, hidden: Set<Int64>, context: VisibilityContext, accountId: Int64, userDefaults: UserDefaults? = nil) -> Bool {
        switch context {
        case .hiddenList:
            return true
        case .shareSheet:
            if hidden.contains(peerIdValue) {
                return showHiddenChatsInShareList(accountId: accountId, userDefaults: userDefaults)
            }
            return true
        case .mainList, .search:
            return !hidden.contains(peerIdValue)
        }
    }

    /// Convenience over a store. `peerIdValue` is `PeerId.toInt64()`.
    public static func isDialogVisible(peerIdValue: Int64, accountId: Int64, store: HiddenChatStore, context: VisibilityContext) -> Bool {
        return isDialogVisible(peerIdValue: peerIdValue, hidden: store.hiddenPeerIdSet(), context: context, accountId: accountId)
    }

    // MARK: - List filtering

    /// Anything that can appear in a dialog list must expose the peer id it
    /// belongs to, as the raw `Int64` value. Conform `EngineChatList.Item`
    /// (via `item.peerId.toInt64()`), `EngineRenderedPeer`, search-result
    /// rows and share-sheet rows to this at the call site — do not widen it
    /// to `Any`.
    public protocol HiddenChatDialogRepresentable {
        var hiddenChatPeerIdValue: Int64 { get }
    }

    /// The main chat-list rule (H1): drop every hidden dialog, in every
    /// group (root, archive, folders). Preserves order and all other entries.
    /// Apply to the `EngineChatList` items *after* the engine signal emits
    /// and *before* the list node diffs — see patch `w8-chatlist.patch.txt`.
    public static func filteredDialogs<T: HiddenChatDialogRepresentable>(_ dialogs: [T], hidden: Set<Int64>) -> [T] {
        guard !hidden.isEmpty else {
            return dialogs
        }
        return dialogs.filter { !hidden.contains($0.hiddenChatPeerIdValue) }
    }

    /// Same rule over raw peer-id values (e.g. `chatListPeers` results,
    /// `searchLocalPeers` ids, badge/unread accounting).
    public static func filteredPeerIdValues(_ peerIdValues: [Int64], hidden: Set<Int64>) -> [Int64] {
        guard !hidden.isEmpty else {
            return peerIdValues
        }
        return peerIdValues.filter { !hidden.contains($0) }
    }

    /// Search exclusion (H1): hidden dialogs are removed from peer results,
    /// and message results whose `peerIdValue` is hidden are removed too —
    /// a matching message inside a hidden chat would otherwise leak the
    /// chat's existence, its title and a snippet. Apply to both local peer
    /// search and global search; see patch `w8-search.patch.txt`.
    public static func filteredSearchResults<T: HiddenChatDialogRepresentable>(_ results: [T], hidden: Set<Int64>) -> [T] {
        return filteredDialogs(results, hidden: hidden)
    }

    /// Share-sheet exclusion (H5): hidden chats are removed unless the user
    /// opted in with `showHiddenChatsInShareList` (default off). The Share
    /// extension target must apply the same rule — it reads the same
    /// app-group defaults; see patch `w8-share.patch.txt`.
    public static func filteredShareTargets<T: HiddenChatDialogRepresentable>(_ targets: [T], hidden: Set<Int64>, accountId: Int64, userDefaults: UserDefaults? = nil) -> [T] {
        if hidden.isEmpty {
            return targets
        }
        if showHiddenChatsInShareList(accountId: accountId, userDefaults: userDefaults) {
            return targets
        }
        return targets.filter { !hidden.contains($0.hiddenChatPeerIdValue) }
    }

    // MARK: - Notifications (H6)

    /// What the Notification Service extension may do with a notification
    /// for a peer. H6 (ARSC `0x7f1015c7/0x7f1015c8`): "Hidden chats
    /// notifications will be shown in notification bar without message
    /// details" — the user is told *something* arrived, but nothing about
    /// *what* or *from whom*.
    public enum NotificationContentRule {
        /// Normal notification: title, sender, body as usual.
        case normal
        /// Show a notification, but with no message details (H6).
        case genericOnly
    }

    /// The H6 rule for one peer. Hidden chats always get `.genericOnly`;
    /// everything else is `.normal`.
    public static func notificationContentRule(peerIdValue: Int64, hidden: Set<Int64>) -> NotificationContentRule {
        return hidden.contains(peerIdValue) ? .genericOnly : .normal
    }

    /// Convenience over a store.
    public static func notificationContentRule(peerIdValue: Int64, store: HiddenChatStore) -> NotificationContentRule {
        return notificationContentRule(peerIdValue: peerIdValue, hidden: store.hiddenPeerIdSet())
    }

    /// The generic replacement content for a hidden chat's notification.
    /// Deliberately contains no sender name, no chat title, no message
    /// text, no media description and no reply affordance. The notification
    /// must also not carry a thread identifier, category or donated intent
    /// naming the chat — see patch `w8-notifications.patch.txt`.
    public struct GenericNotificationContent {
        /// Generic title, e.g. the app name. Never the chat or sender name.
        public let title: String
        /// Generic body, e.g. "New message". Never message content.
        public let body: String
        /// No subtitle: a subtitle would name the chat or sender.
        public let subtitle: String? = nil

        public init(title: String, body: String) {
            self.title = title
            self.body = body
        }
    }

    /// Builds the generic content for a hidden chat. Callers supply the
    /// app display name and the localised "New message" string from their
    /// own strings table (this module owns no localised strings, so it
    /// cannot invent them — pass them in).
    public static func genericNotificationContent(appName: String, newMessageText: String) -> GenericNotificationContent {
        return GenericNotificationContent(title: appName, body: newMessageText)
    }

    // MARK: - Unread / badge accounting

    /// Hidden chats must not leak through the app badge or the chat-list
    /// unread totals: a badge count that jumps when a hidden chat receives a
    /// message reveals that a hidden chat exists and is active. Hidden
    /// dialogs contribute **zero** to badge and total-unread counts.
    /// (Open integration point: the badge/total-unread computation must call
    /// this per dialog; the patch proposals flag the exact site for Mac
    /// verification — the total-unread signal currently has no per-dialog
    /// hook in the files inspected.)
    public static func countsTowardUnreadBadge(peerIdValue: Int64, hidden: Set<Int64>) -> Bool {
        return !hidden.contains(peerIdValue)
    }
}
