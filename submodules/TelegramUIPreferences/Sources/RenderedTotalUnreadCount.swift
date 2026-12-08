import SGHiddenChats // MARK: Swiftgram — hidden chats badge exclusion (07-F8)
import Foundation
import TelegramCore
import SwiftSignalKit

public enum RenderedTotalUnreadCountType {
    case raw
    case filtered
}

public func renderedTotalUnreadCount(inAppSettings: InAppNotificationSettings, totalUnreadState: EngineChatListTotalUnreadState) -> (Int32, RenderedTotalUnreadCountType) {
    let type: RenderedTotalUnreadCountType
    switch inAppSettings.totalUnreadCountDisplayStyle {
        case .filtered:
            type = .filtered
    }
    return (totalUnreadState.count(for: inAppSettings.totalUnreadCountDisplayStyle.category, in: inAppSettings.totalUnreadCountDisplayCategory.statsType, with: inAppSettings.totalUnreadCountIncludeTags), type)
}

public func renderedTotalUnreadCount(accountManager: AccountManager<TelegramAccountManagerTypes>, engine: TelegramEngine) -> Signal<(Int32, RenderedTotalUnreadCountType), NoError> {
    let accountId = engine.account.id.int64
    // Audit 07-F8: hidden chats contribute zero to the total-unread
    // badge. The Postbox aggregate has no per-dialog hook, so subtract
    // each hidden peer's contribution (muted-aware, since the display
    // style is `.filtered`; chats-vs-messages honoured). Rebuilds on
    // hide/unhide. Caveat: a narrowed `totalUnreadCountIncludeTags`
    // (non-default) can over-subtract a hidden peer outside the tags;
    // clamped at zero.
    return combineLatest(
        accountManager.sharedData(keys: [ApplicationSpecificSharedDataKeys.inAppNotificationSettings]),
        sgHiddenChatsDidChangeSignal()
    )
    |> mapToSignal { sharedData, _ -> Signal<(Int32, RenderedTotalUnreadCountType), NoError> in
        let inAppSettings: InAppNotificationSettings
        if let value = sharedData.entries[ApplicationSpecificSharedDataKeys.inAppNotificationSettings]?.get(InAppNotificationSettings.self) {
            inAppSettings = value
        } else {
            inAppSettings = .defaultSettings
        }
        let hiddenPeerIds = HiddenChatStore.filterPeerIdSet(accountId: accountId).map { EnginePeer.Id($0) }
        let totalSignal = engine.data.subscribe(
            TelegramEngine.EngineData.Item.Messages.TotalReadCounters()
        )
        if hiddenPeerIds.isEmpty {
            return totalSignal
            |> map { totalReadCounters -> (Int32, RenderedTotalUnreadCountType) in
                return (totalReadCounters.count(for: inAppSettings.totalUnreadCountDisplayStyle.category, in: inAppSettings.totalUnreadCountDisplayCategory.statsType, with: inAppSettings.totalUnreadCountIncludeTags), .filtered)
            }
        }
        return combineLatest(
            totalSignal,
            engine.data.subscribe(
                EngineDataMap(hiddenPeerIds.map { TelegramEngine.EngineData.Item.Messages.PeerUnreadState(id: $0) }),
                EngineDataMap(hiddenPeerIds.map { TelegramEngine.EngineData.Item.Peer.NotificationSettings(id: $0) }),
                EngineDataMap(hiddenPeerIds.map { TelegramEngine.EngineData.Item.Peer.Peer(id: $0) }),
                TelegramEngine.EngineData.Item.NotificationSettings.Global()
            )
        )
        |> map { totalReadCounters, hiddenData -> (Int32, RenderedTotalUnreadCountType) in
            let (unreadStates, notificationSettings, peers, globalSettings) = hiddenData
            var total = totalReadCounters.count(for: inAppSettings.totalUnreadCountDisplayStyle.category, in: inAppSettings.totalUnreadCountDisplayCategory.statsType, with: inAppSettings.totalUnreadCountIncludeTags)
            for peerId in hiddenPeerIds {
                guard let unread = unreadStates[peerId], unread.count > 0 || unread.isMarkedUnread else {
                    continue
                }
                // Filtered counters exclude muted chats; only subtract
                // a hidden chat the aggregate actually counted.
                var isMuted = false
                if let settings = notificationSettings[peerId] {
                    if case let .muted(until) = settings.muteState, until >= Int32(CFAbsoluteTimeGetCurrent() + NSTimeIntervalSince1970) {
                        isMuted = true
                    } else if case .default = settings.muteState, let maybePeer = peers[peerId], let peer = maybePeer {
                        if case .user = peer {
                            isMuted = !globalSettings.privateChats.enabled
                        } else if case .legacyGroup = peer {
                            isMuted = !globalSettings.groupChats.enabled
                        } else if case let .channel(channel) = peer {
                            switch channel.info {
                            case .group:
                                isMuted = !globalSettings.groupChats.enabled
                            case .broadcast:
                                isMuted = !globalSettings.channels.enabled
                            }
                        }
                    }
                }
                if isMuted {
                    continue
                }
                switch inAppSettings.totalUnreadCountDisplayCategory {
                case .messages:
                    total -= Int32(unread.count)
                case .chats:
                    total -= 1
                }
            }
            return (max(0, total), .filtered)
        }
    }
    |> distinctUntilChanged(isEqual: { lhs, rhs in
        return lhs == rhs
    })
}
