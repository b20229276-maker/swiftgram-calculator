import Foundation
import UIKit
import Display
import AccountContext
import SGHiddenAccounts // MARK: Swiftgram — hidden accounts (H2) + per-account mute (H9)
import TelegramPresentationData
import PresentationDataUtils
import SwiftSignalKit
import ContextUI
import TelegramCore
import AvatarNode
import AsyncDisplayKit
import ComponentFlow
import ComponentDisplayAdapters
import EmojiStatusComponent
import SettingsUI

extension PeerInfoScreenNode {
    func accountContextMenuItems(context: AccountContext, logout: @escaping () -> Void) -> Signal<[ContextMenuItem], NoError> {
        let strings = context.sharedContext.currentPresentationData.with({ $0 }).strings
        // MARK: Swiftgram — hidden accounts (H2) / mute (H9). `context`
        // here is the TEMP context for the target account
        // (makeTempAccountContext in accountContextMenu), so its
        // account id IS the target account. The current account id is
        // captured outside the map: the map closure must not capture
        // self strongly.
        let accountId = context.account.id.int64
        let currentAccountId = self.context.account.id.int64
        let isCurrentAccount = accountId == currentAccountId
        return context.engine.messages.unreadChatListPeerIds(groupId: .root, filterPredicate: nil)
        |> map { unreadChatListPeerIds -> [ContextMenuItem] in
            var items: [ContextMenuItem] = []
            
            if !unreadChatListPeerIds.isEmpty {
                items.append(.action(ContextMenuActionItem(text: strings.ChatList_Context_MarkAllAsRead, icon: { theme in generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/MarkAsRead"), color: theme.contextMenu.primaryColor) }, action: { _, f in
                    let _ = (context.engine.messages.markAllChatsAsReadInteractively(items: [(groupId: .root, filterPredicate: nil)])
                    |> deliverOnMainQueue).startStandalone(completed: {
                        f(.default)
                    })
                })))
            }
            
            // MARK: Swiftgram — hidden accounts (H2): hide this account.
            // Copy is the Android-verbatim English from
            // SGHiddenAccountStrings; Worker 3 (strings) owns
            // localisation — do not ship these literals as final copy.
            // Icon: no "Chat/Context Menu/Hide" asset exists in the
            // catalogue, so the nil-image pattern is used (same as the
            // Swiftgram Debug row). The row is only offered while the
            // account is visible; unhiding lives in the settings screen
            // (Worker 3) — this menu must never be reachable for a
            // hidden account (see the preview guard below).
            if !SGHiddenAccounts.shared.isAccountHidden(accountId) {
                items.append(.action(ContextMenuActionItem(text: SGHiddenAccountStrings.hideAccount, icon: { theme in generateTintedImage(image: nil, color: theme.contextMenu.primaryColor) }, action: { [weak self] _, f in
                    if isCurrentAccount {
                        // The module refuses to hide the active account
                        // (setHidden returns false); explain why instead
                        // of silently doing nothing. Same
                        // textAlertController pattern as logoutAccount.
                        if let self {
                            let controller = textAlertController(
                                context: self.context,
                                updatedPresentationData: self.controller?.updatedPresentationData,
                                title: nil,
                                text: "You can't hide the account you're currently using.", // MARK: Swiftgram — localise (Worker 3)
                                actions: [
                                    TextAlertAction(type: .genericAction, title: strings.Common_OK, action: {
                                    })
                                ],
                                parseMarkdown: false
                            )
                            self.controller?.present(controller, in: .window(.root))
                        }
                    } else {
                        SGHiddenAccounts.shared.setHidden(accountId, hidden: true, currentAccountId: currentAccountId)
                    }
                    f(.default)
                })))
            }

            // MARK: Swiftgram — per-account mute (H9, mute part only).
            // Muting the active account IS allowed (unlike hiding).
            // Mute suppresses push for that account only.
            let isMuted = SGHiddenAccounts.shared.isAccountMuted(accountId)
            items.append(.action(ContextMenuActionItem(text: isMuted ? SGHiddenAccountStrings.unmuteAccount : SGHiddenAccountStrings.muteAccount, icon: { theme in generateTintedImage(image: nil, color: theme.contextMenu.primaryColor) }, action: { _, f in
                SGHiddenAccounts.shared.setMuted(accountId, muted: !isMuted)
                f(.default)
            })))
            
            items.append(.action(ContextMenuActionItem(text: strings.Settings_Context_Logout, textColor: .destructive, icon: { theme in generateTintedImage(image: UIImage(bundleImageName: "Chat/Context Menu/Logout"), color: theme.contextMenu.destructiveColor) }, action: { _, f in
                logout()
                f(.default)
            })))
            
            return items
        }
    }
    
    func accountContextMenu(id: AccountRecordId, node: ASDisplayNode, gesture: ContextGesture?) {
        var selectedAccount: Account?
        let _ = (self.accountsAndPeers.get()
        |> take(1)
        |> deliverOnMainQueue).startStandalone(next: { accountsAndPeers in
            for (account, _, _) in accountsAndPeers {
                if account.account.id == id {
                    selectedAccount = account.account
                    break
                }
            }
        })
        if let selectedAccount = selectedAccount {
            // MARK: Swiftgram — hidden accounts (H2) preview guard:
            // never build the chat-list preview for a hidden account —
            // the preview would show that account's chats inside the
            // context menu. Defence in depth: the rows are already
            // filtered in PeerInfoSettingsItems and in both
            // tabBarItemContextAction menus, so this should be
            // unreachable in normal use.
            if SGHiddenAccounts.shared.isAccountHidden(id.int64) {
                gesture?.cancel()
                return
            }
            let accountContext = self.context.sharedContext.makeTempAccountContext(account: selectedAccount)
            let chatListController = accountContext.sharedContext.makeChatListController(context: accountContext, location: .chatList(groupId: EngineChatList.Group(.root)), controlsHistoryPreload: false, hideNetworkActivityStatus: true, previewing: true, enableDebugActions: false)
                    
            let contextController = makeContextController(presentationData: self.presentationData, source: .controller(ContextControllerContentSourceImpl(controller: chatListController, sourceNode: node)), items: accountContextMenuItems(context: accountContext, logout: { [weak self] in
                self?.logoutAccount(id: id)
            }) |> map { ContextController.Items(content: .list($0)) }, gesture: gesture)
            self.controller?.presentInGlobalOverlay(contextController)
        } else {
            gesture?.cancel()
        }
    }

    func switchToAccount(id: AccountRecordId) {
        self.accountsAndPeers.set(.never())
        self.context.sharedContext.switchToAccount(id: id, fromSettingsController: nil, withChatListController: nil)
    }
    
    func logoutAccount(id: AccountRecordId) {
        let presentationData = self.presentationData
        self.logoutConfirmationDisposable.set(nil)
        self.logoutConfirmationDisposable.set((self.context.sharedContext.activeAccountContexts
        |> take(1)
        |> mapToSignal { primary, accounts, _ -> Signal<String, NoError> in
            let accountContext: AccountContext?
            if let primary, primary.account.id == id {
                accountContext = primary
            } else {
                accountContext = accounts.first(where: { $0.0 == id })?.1
            }
            guard let accountContext else { return .complete() }
            return logoutConfirmationText(context: accountContext, presentationData: presentationData)
        }
        |> deliverOnMainQueue).start(next: { [weak self] text in
            guard let self else { return }
            let controller = textAlertController(
                context: self.context,
                updatedPresentationData: self.controller?.updatedPresentationData,
                title: presentationData.strings.Settings_LogoutConfirmationTitle,
                text: text,
                actions: [
                    TextAlertAction(type: .genericAction, title: presentationData.strings.Common_Cancel, action: {
                    }),
                    TextAlertAction(type: .defaultDestructiveAction, title: presentationData.strings.Settings_Logout, action: { [weak self] in
                        if let strongSelf = self {
                            let _ = logoutFromAccount(id: id, accountManager: strongSelf.context.sharedContext.accountManager, alreadyLoggedOutRemotely: false).startStandalone()
                        }
                    })
                ],
                parseMarkdown: true
            )
            self.controller?.present(controller, in: .window(.root))
        }))
    }
}

final class PeerInfoControllerContextReferenceContentSource: ContextReferenceContentSource {
    let controller: ViewController
    let sourceView: UIView
    let insets: UIEdgeInsets
    let contentInsets: UIEdgeInsets
    
    init(controller: ViewController, sourceView: UIView, insets: UIEdgeInsets, contentInsets: UIEdgeInsets = UIEdgeInsets()) {
        self.controller = controller
        self.sourceView = sourceView
        self.insets = insets
        self.contentInsets = contentInsets
    }
    
    func transitionInfo() -> ContextControllerReferenceViewInfo? {
        return ContextControllerReferenceViewInfo(referenceView: self.sourceView, contentAreaInScreenSpace: mainWindowScreenBounds.inset(by: self.insets), insets: self.contentInsets)
    }
}

final class HeaderContextReferenceContentSource: ContextReferenceContentSource {
    private let controller: ViewController
    private let sourceView: UIView

    init(controller: ViewController, sourceView: UIView) {
        self.controller = controller
        self.sourceView = sourceView
    }

    func transitionInfo() -> ContextControllerReferenceViewInfo? {
        return ContextControllerReferenceViewInfo(referenceView: self.sourceView, contentAreaInScreenSpace: mainWindowScreenBounds)
    }
}

private func cancelContextGestures(view: UIView) {
    if let gestureRecognizers = view.gestureRecognizers {
        for gesture in gestureRecognizers {
            if let gesture = gesture as? ContextGesture {
                gesture.cancel()
            }
        }
    }
    for subview in view.subviews {
        cancelContextGestures(view: subview)
    }
}
