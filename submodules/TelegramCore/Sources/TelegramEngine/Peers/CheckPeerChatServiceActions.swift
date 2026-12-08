import Foundation
import Postbox
import SwiftSignalKit
import SGGhostRead


func _internal_checkPeerChatServiceActions(postbox: Postbox, peerId: PeerId) -> Signal<Void, NoError> {
    return postbox.transaction { transaction -> Void in
        // Ghost Mode G2 (audit 03 #19): do not clear the marked-unread
        // flag (or queue its push) while secretly-read is on. Layer
        // negotiation below still runs.
        if GhostReadGate.shouldMarkRead() {
            transaction.applyMarkUnread(peerId: peerId, namespace: Namespaces.Message.SecretIncoming, value: false, interactive: true)
        }
        
        if peerId.namespace == Namespaces.Peer.SecretChat {
            if let state = transaction.getPeerChatState(peerId) as? SecretChatState {
                let updatedState = secretChatCheckLayerNegotiationIfNeeded(transaction: transaction, peerId: peerId, state: state)
                if state != updatedState {
                    transaction.setPeerChatState(peerId, state: updatedState)
                }
            }
        }
    }
}
