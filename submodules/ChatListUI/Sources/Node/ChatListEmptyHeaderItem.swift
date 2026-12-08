import Foundation
import UIKit
import AsyncDisplayKit
import Display
import SwiftSignalKit
import TelegramPresentationData
import ListSectionHeaderNode
import AppBundle

class ChatListEmptyHeaderItem: ListViewItem {
    var neighborDescriptor: AnyEquatable {
        return AnyEquatable.noNeighborInfluence
    }

    let theme: PresentationTheme?
    let showSignature: Bool

    let selectable: Bool = false

    init(theme: PresentationTheme? = nil, showSignature: Bool = false) {
        self.theme = theme
        self.showSignature = showSignature
    }

    func nodeConfiguredForParams(async: @escaping (@escaping () -> Void) -> Void, params: ListViewItemLayoutParams, synchronousLoads: Bool, neighbors: ListViewItemNeighbors, completion: @escaping (ListViewItemNode, @escaping () -> (Signal<Void, NoError>?, (ListViewItemApply) -> Void)) -> Void) {
        async {
            let node = ChatListEmptyHeaderItemNode()

            let (nodeLayout, apply) = node.asyncLayout()(self, params, false)

            node.insets = nodeLayout.insets
            node.contentSize = nodeLayout.contentSize

            Queue.mainQueue().async {
                completion(node, {
                    return (nil, { _ in
                        apply()
                    })
                })
            }
        }
    }

    func updateNode(async: @escaping (@escaping () -> Void) -> Void, node: @escaping () -> ListViewItemNode, params: ListViewItemLayoutParams, neighbors: ListViewItemNeighbors, animation: ListViewItemUpdateAnimation, completion: @escaping (ListViewItemNodeLayout, @escaping (ListViewItemApply) -> Void) -> Void) {
        Queue.mainQueue().async {
            assert(node() is ChatListEmptyHeaderItemNode)
            if let nodeValue = node() as? ChatListEmptyHeaderItemNode {

                let layout = nodeValue.asyncLayout()
                async {
                    let (nodeLayout, apply) = layout(self, params, neighbors.next == nil)
                    Queue.mainQueue().async {
                        completion(nodeLayout, { _ in
                            apply()
                        })
                    }
                }
            }
        }
    }
}

class ChatListEmptyHeaderItemNode: ListViewItemNode {
    private var item: ChatListEmptyHeaderItem?
    private var signatureNode: TextNode?

    required init() {
        super.init(layerBacked: false)
    }

    override func layoutForParams(_ params: ListViewItemLayoutParams, item: ListViewItem, neighbors: ListViewItemNeighbors) {
        let layout = self.asyncLayout()
        let (_, apply) = layout(item as! ChatListEmptyHeaderItem, params, neighbors.next == nil)
        apply()
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        return nil
    }

    func asyncLayout() -> (_ item: ChatListEmptyHeaderItem, _ params: ListViewItemLayoutParams, _ isLast: Bool) -> (ListViewItemNodeLayout, () -> Void) {
        let makeSignatureLayout = TextNode.asyncLayout(self.signatureNode ?? TextNode())

        return { [weak self] item, params, last in
            // MARK: Swiftgram — "A&R" signature label above the chat rows (below the stories header)
            let showSignature = item.showSignature && item.theme != nil
            let height: CGFloat = showSignature ? 24.0 : 0.0
            let layout = ListViewItemNodeLayout(contentSize: CGSize(width: params.width, height: height), insets: UIEdgeInsets())

            var signatureLayout: (TextNodeLayout, () -> TextNode)?
            if showSignature, let theme = item.theme {
                signatureLayout = makeSignatureLayout(TextNodeLayoutArguments(
                    attributedString: NSAttributedString(string: "A&R", font: Font.medium(13.0), textColor: theme.chatList.dateTextColor),
                    maximumNumberOfLines: 1,
                    truncationType: .end,
                    constrainedSize: CGSize(width: params.width - params.leftInset - params.rightInset, height: height),
                    alignment: .center
                ))
            }

            return (layout, { [weak self] in
                guard let strongSelf = self else {
                    return
                }
                strongSelf.item = item

                if let signatureLayout {
                    let signatureNode = signatureLayout.1()
                    if strongSelf.signatureNode !== signatureNode {
                        strongSelf.signatureNode?.removeFromSupernode()
                        strongSelf.signatureNode = signatureNode
                        strongSelf.addSubnode(signatureNode)
                    }
                    signatureNode.isHidden = false
                    let signatureSize = signatureLayout.0.size
                    signatureNode.frame = CGRect(x: floor((params.width - signatureSize.width) / 2.0), y: floor((height - signatureSize.height) / 2.0), width: signatureSize.width, height: signatureSize.height)
                } else {
                    strongSelf.signatureNode?.isHidden = true
                }

                strongSelf.contentSize = layout.contentSize
                strongSelf.insets = layout.insets
            })
        }
    }
}
