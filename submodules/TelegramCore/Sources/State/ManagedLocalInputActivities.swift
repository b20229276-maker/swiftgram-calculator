import Foundation
import Postbox
import SwiftSignalKit
internal import TelegramApi
import MtProtoKit
import SGGhostTyping


public struct PeerActivitySpace: Hashable {
    public enum Category: Equatable, Hashable {
        case global
        case thread(Int64)
        case voiceChat
    }
    
    public var peerId: PeerId
    public var category: Category
    
    public init(peerId: PeerId, category: Category) {
        self.peerId = peerId
        self.category = category
    }
}

struct PeerInputActivityRecord: Equatable {
    let activity: PeerInputActivity
    let updateId: Int32
}

private final class ManagedLocalTypingActivitiesContext {
    private var disposables: [PeerActivitySpace: (PeerInputActivityRecord, MetaDisposable)] = [:]
    
    func update(activities: [PeerActivitySpace: [(PeerId, PeerInputActivityRecord)]]) -> (start: [(PeerActivitySpace, PeerInputActivityRecord?, MetaDisposable)], dispose: [MetaDisposable], removed: [PeerActivitySpace]) {
        var start: [(PeerActivitySpace, PeerInputActivityRecord?, MetaDisposable)] = []
        var dispose: [MetaDisposable] = []
        
        var validPeerIds = Set<PeerActivitySpace>()
        for (peerId, record) in activities {
            if let activity = record.first?.1 {
                validPeerIds.insert(peerId)
                
                let currentRecord = self.disposables[peerId]
                if currentRecord == nil || currentRecord!.0 != activity {
                    if let disposable = currentRecord?.1 {
                        dispose.append(disposable)
                    }
                    
                    let disposable = MetaDisposable()
                    start.append((peerId, activity, disposable))
                    
                    self.disposables[peerId] = (activity, disposable)
                }
            }
        }
        
        var removePeerIds: [PeerActivitySpace] = []
        for key in self.disposables.keys {
            if !validPeerIds.contains(key) {
                removePeerIds.append(key)
            }
        }
        
        for peerId in removePeerIds {
            dispose.append(self.disposables[peerId]!.1)
            self.disposables.removeValue(forKey: peerId)
        }
        
        return (start, dispose, removePeerIds)
    }
    
    func dispose() {
        for (_, record) in self.disposables {
            record.1.dispose()
        }
        self.disposables.removeAll()
    }
}

func managedLocalTypingActivities(activities: Signal<[PeerActivitySpace: [(PeerId, PeerInputActivityRecord)]], NoError>, postbox: Postbox, network: Network, accountPeerId: PeerId) -> Signal<Void, NoError> {
    return Signal { subscriber in
        let context = Atomic(value: ManagedLocalTypingActivitiesContext())
        // Ghost Mode G4 (audit 05 F2): spaces whose activity was actually
        // sent (gate was off at start). If hide-typing is enabled
        // mid-activity, exactly one cancel is sent for such a space —
        // on its next refresh or on clear, whichever comes first —
        // instead of leaving the peer seeing "typing…" until server
        // expiry. A space never sent gets no cancel (an untracked cancel
        // is itself a setTyping to a peer who saw nothing).
        let sentSpaces = Atomic<Set<PeerActivitySpace>>(value: Set())
        func threadId(for space: PeerActivitySpace) -> Int64? {
            switch space.category {
            case let .thread(id):
                return id
            default:
                return nil
            }
        }
        let disposable = activities.start(next: { activities in
            let (start, dispose, removed) = context.with { context in
                return context.update(activities: activities)
            }
            
            for disposable in dispose {
                disposable.dispose()
            }
            
            for space in removed {
                var wasSent = false
                let _ = sentSpaces.modify { spaces in
                    var spaces = spaces
                    wasSent = spaces.remove(space) != nil
                    return spaces
                }
                if wasSent && GhostTypingGate.isHideTypingActive {
                    let _ = requestActivity(postbox: postbox, network: network, accountPeerId: accountPeerId, peerId: space.peerId, threadId: threadId(for: space), activity: nil, isGhostCancel: true).start()
                }
            }
            
            for (peerId, activity, disposable) in start {
                if GhostTypingGate.isHideTypingActive {
                    var wasSent = false
                    let _ = sentSpaces.modify { spaces in
                        var spaces = spaces
                        wasSent = spaces.remove(peerId) != nil
                        return spaces
                    }
                    if wasSent {
                        disposable.set(requestActivity(postbox: postbox, network: network, accountPeerId: accountPeerId, peerId: peerId.peerId, threadId: threadId(for: peerId), activity: nil, isGhostCancel: true).start())
                        continue
                    }
                } else if activity != nil {
                    let _ = sentSpaces.modify { spaces in
                        var spaces = spaces
                        spaces.insert(peerId)
                        return spaces
                    }
                }
                disposable.set(requestActivity(postbox: postbox, network: network, accountPeerId: accountPeerId, peerId: peerId.peerId, threadId: threadId(for: peerId), activity: activity?.activity).start())
            }
        })
        return ActionDisposable {
            disposable.dispose()
            
            context.with { context -> Void in
                context.dispose()
            }
        }
    }
}

private func actionFromActivity(_ activity: PeerInputActivity?) -> Api.SendMessageAction {
    if let activity = activity {
        switch activity {
            case .typingText:
                return .sendMessageTypingAction
            case .recordingVoice:
                return .sendMessageRecordAudioAction
            case .playingGame:
                return .sendMessageGamePlayAction
            case let .uploadingFile(progress):
                return .sendMessageUploadDocumentAction(.init(progress: progress))
            case let .uploadingPhoto(progress):
                return .sendMessageUploadPhotoAction(.init(progress: progress))
            case let .uploadingVideo(progress):
                return .sendMessageUploadVideoAction(.init(progress: progress))
            case .recordingInstantVideo:
                return .sendMessageRecordRoundAction
            case let .uploadingInstantVideo(progress):
                return .sendMessageUploadRoundAction(.init(progress: progress))
            case .speakingInGroupCall:
                return .speakingInGroupCallAction
            case .choosingSticker:
                return .sendMessageChooseStickerAction
            case let .interactingWithEmoji(emoticon, messageId, interaction):
                return .sendMessageEmojiInteraction(.init(emoticon: emoticon, msgId: messageId.id, interaction: interaction?.apiDataJson ?? .dataJSON(.init(data: ""))))
            case let .seeingEmojiInteraction(emoticon):
                return .sendMessageEmojiInteractionSeen(.init(emoticon: emoticon))
        }
    } else {
        return .sendMessageCancelAction
    }
}

private func requestActivity(postbox: Postbox, network: Network, accountPeerId: PeerId, peerId: PeerId, threadId: Int64?, activity: PeerInputActivity?, isGhostCancel: Bool = false) -> Signal<Void, NoError> {
    // Ghost Mode — Hide Typing (G4): suppress the network send of every
    // local activity while the gate is on. Local activity records and all
    // local UI are untouched; only the `messages.setTyping` /
    // `messages.setEncryptedTyping` request is skipped. `activity == nil`
    // is suppressed too, EXCEPT the one tracked cancel for an activity
    // that was sent before the gate turned on (`isGhostCancel`, audit
    // 05 F2 — the manager above guarantees it fires at most once per
    // sent space, and secret chats never receive it: their branch below
    // requires `.typingText`). Single-check form: the policy
    // today suppresses ALL kinds uniformly (W6 recommendation, agreed by
    // R2); the per-kind `shouldSendActivity(_:)` API is exercised by the
    // P2 call-site patches instead.
    if GhostTypingGate.isHideTypingActive && !isGhostCancel {
        return .complete()
    }
    return postbox.transaction { transaction -> Signal<Void, NoError> in
        // Audit 05 F3: re-check at request time, not only before the
        // async transaction — enabling hide-typing in between must not
        // let one last activity out.
        if GhostTypingGate.isHideTypingActive && !isGhostCancel {
            return .complete()
        }
        if let peer = transaction.getPeer(peerId) {
            if peerId == accountPeerId {
                return .complete()
            }
            if let channel = peer as? TelegramChannel, case .broadcast = channel.info {
                if let activity = activity {
                    switch activity {
                    case .speakingInGroupCall:
                        break
                    default:
                        return .complete()
                    }
                }
            }
            if let _ = peer as? TelegramUser {
                if let presence = transaction.getPeerPresence(peerId: peerId) as? TelegramUserPresence {
                    switch presence.status {
                    case .none, .lastWeek, .lastMonth:
                        return .complete()
                    case .recently:
                        break
                    case let .present(statusTimestamp):
                        let timestamp = Int32(CFAbsoluteTimeGetCurrent() + NSTimeIntervalSince1970)
                        if statusTimestamp < timestamp - 30 {
                            return .complete()
                        }
                    }
                } else {
                    return .complete()
                }
            }
            
            if let inputPeer = apiInputPeer(peer) {
                var flags: Int32 = 0
                let topMessageId = threadId.flatMap { Int32(clamping: $0) }
                if topMessageId != nil {
                    flags |= 1 << 0
                }
                return network.request(Api.functions.messages.setTyping(flags: flags, peer: inputPeer, topMsgId: topMessageId, action: actionFromActivity(activity)))
                |> `catch` { _ -> Signal<Api.Bool, NoError> in
                    return .single(.boolFalse)
                }
                |> mapToSignal { _ -> Signal<Void, NoError> in
                    return .complete()
                }
            } else if let peer = peer as? TelegramSecretChat, activity == .typingText {
                let _ = PeerId(peer.id.toInt64())
                return network.request(Api.functions.messages.setEncryptedTyping(peer: .inputEncryptedChat(.init(chatId: Int32(peer.id.id._internalGetInt64Value()), accessHash: peer.accessHash)), typing: .boolTrue))
                |> `catch` { _ -> Signal<Api.Bool, NoError> in
                    return .single(.boolFalse)
                }
                |> mapToSignal { _ -> Signal<Void, NoError> in
                    return .complete()
                }
            } else {
                return .complete()
            }
        } else {
            return .complete()
        }
    } |> switchToLatest
}
