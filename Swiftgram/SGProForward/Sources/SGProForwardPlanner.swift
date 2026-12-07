import Foundation

/// One-tap Pro Forward planning.
///
/// Pro Forward is NOT a new forwarding mechanism and NOT a bypass: stock
/// Telegram iOS already forwards with the sender name hidden through
/// `ForwardOptionsMessageAttribute(hideNames:)` (see
/// `ChatControllerForwardMessages.swift:160` and the Hide/Show Senders Name
/// toggle in `Chat/ChatMessageActionOptions.swift`). Pro Forward is a
/// one-tap action that pre-sets `hideNames = true` and skips the
/// forward-options sheet, using the exact same attribute and the exact
/// same eligibility rules as stock.
///
/// The eligibility rules below are a line-for-line port of the stock
/// decisions in `ChatMessageActionOptions.swift` (~lines 200-251):
/// - `canHideNames = hasNotOwnMessages && hasOther` where `hasOther`
///   excludes dice / widget messages ("a widget, as a dice, is never
///   forwarded without its sender"), and is forced `false` for secret
///   chats and for paid-content messages.
/// - `hideNamesEnabled = !(hasRichMessages && !isPremium)`: formatted
///   (rich-text) messages can only hide names with Telegram Premium.
///   Stock shows a Premium paywall toast in that case
///   (`maybePresentForwardRichTextPremiumToast`); this planner returns
///   `.needsPremium` instead of silently forwarding with names shown or,
///   worse, stripping the names anyway.
///
/// If stock changes those rules, update this planner in the same change.
public struct SGForwardedMessageFlags: Equatable {
    /// At least one selected message is not the user's own, or is itself
    /// a forward (`message.id.peerId == accountPeerId && forwardInfo == nil`
    /// is the "own" case in stock).
    public var hasNotOwnMessages: Bool
    /// At least one selected message is forwardable without its sender.
    /// Stock (`ChatMessageActionOptions.swift:201-239`): `hasOther` is set
    /// for any message that is NOT dice/widget — paid-content messages
    /// DO set it; they are excluded later by the separate `hasPaid`
    /// check that forces `canHideNames = false`. So this flag mirrors
    /// stock exactly (dice/widget excluded, paid included) and the paid
    /// exclusion lives in `hasPaidContent`, not here. R5 fix: the first
    /// draft's doc wrongly said paid messages are excluded from this
    /// flag; the computed `canHideNames` was the same either way, but
    /// the doc misdescribed stock.
    public var hasOtherForwardableMessages: Bool
    /// Any selected message carries paid content.
    public var hasPaidContent: Bool
    /// The source chat is a secret chat.
    public var isSecretChat: Bool
    /// Any selected message has rich text (formatted content).
    public var hasRichTextMessages: Bool
    /// The current account has Telegram Premium.
    public var isPremium: Bool

    public init(
        hasNotOwnMessages: Bool,
        hasOtherForwardableMessages: Bool,
        hasPaidContent: Bool,
        isSecretChat: Bool,
        hasRichTextMessages: Bool,
        isPremium: Bool
    ) {
        self.hasNotOwnMessages = hasNotOwnMessages
        self.hasOtherForwardableMessages = hasOtherForwardableMessages
        self.hasPaidContent = hasPaidContent
        self.isSecretChat = isSecretChat
        self.hasRichTextMessages = hasRichTextMessages
        self.isPremium = isPremium
    }

    /// Stock `canHideNames` (`ChatMessageActionOptions.swift`).
    public var canHideNames: Bool {
        if isSecretChat || hasPaidContent {
            return false
        }
        return hasNotOwnMessages && hasOtherForwardableMessages
    }

    /// Stock `hideNamesEnabled`: rich-text messages need Premium.
    public var hideNamesEnabled: Bool {
        if hasRichTextMessages && !isPremium {
            return false
        }
        return true
    }
}

/// The outcome of planning a Pro Forward for a selection of messages.
public enum SGProForwardPlan: Equatable {
    /// Forward with `ForwardOptionsMessageAttribute(hideNames: true,
    /// hideCaptions: false)` — the stock attribute, pre-set by one tap.
    case ready(hideNames: Bool)
    /// Names cannot be hidden for this selection at all (secret chat,
    /// paid content, own-only messages, dice/widget only). A plain
    /// forward (names shown) is still possible; the caller must not
    /// present this as a Pro Forward.
    case cannotHideNames(reason: SGProForwardBlockReason)
    /// Names could be hidden, but not for rich-text messages without
    /// Premium. The caller must show the stock Premium paywall/toast
    /// (`maybePresentForwardRichTextPremiumToast` behaviour) and offer a
    /// plain forward instead. Never strip names here.
    case needsPremium

    public var hidesNames: Bool {
        if case .ready(let hideNames) = self {
            return hideNames
        }
        return false
    }
}

public enum SGProForwardBlockReason: Equatable {
    case secretChat
    case paidContent
    case ownMessagesOnly
    case diceOrWidgetOnly
}

/// The step a direct forward takes before committing.
public enum SGDirectForwardStep: Equatable {
    /// Commit the forward immediately with the planned options.
    case commitImmediately(plan: SGProForwardPlan)
    /// Show a confirmation alert first; commit only on confirmation.
    case confirmFirst(plan: SGProForwardPlan)
    /// The direct-forward button must not be offered for this selection.
    case unavailable(reason: SGProForwardBlockReason)
    /// Rich-text sender names need Premium: show the stock Premium
    /// paywall/toast instead of committing or confirming a forward.
    case showPremium(plan: SGProForwardPlan)
}

/// Pure planner for Pro Forward and direct forwarding. No engine calls.
public enum SGProForwardPlanner {
    /// Plans a one-tap Pro Forward for the given selection.
    ///
    /// - Parameter settings: the user's Pro Forward settings. If
    ///   `proForwardHideNamesDefault` is off, the plan is still computed
    ///   (eligibility does not depend on the setting) but `.ready`
    ///   carries `hideNames: false`, i.e. a plain forward.
    public static func plan(
        flags: SGForwardedMessageFlags,
        settings: SGProForwardSettings
    ) -> SGProForwardPlan {
        guard flags.canHideNames else {
            if flags.isSecretChat {
                return .cannotHideNames(reason: .secretChat)
            } else if flags.hasPaidContent {
                return .cannotHideNames(reason: .paidContent)
            } else if !flags.hasNotOwnMessages {
                return .cannotHideNames(reason: .ownMessagesOnly)
            } else {
                return .cannotHideNames(reason: .diceOrWidgetOnly)
            }
        }
        guard flags.hideNamesEnabled else {
            return .needsPremium
        }
        return .ready(hideNames: settings.proForwardHideNamesDefault)
    }

    /// Decides the direct-forward step for a planned forward.
    ///
    /// The direct-forward button ("Show direct forward button", Android)
    /// commits the forward to the chosen destination without opening the
    /// caption/options sheet. When "Confirm Direct Forwarding" is on, a
    /// confirmation alert is shown first. `.needsPremium` never commits
    /// directly: the Premium flow must run instead.
    public static func directForwardStep(
        plan: SGProForwardPlan,
        settings: SGProForwardSettings
    ) -> SGDirectForwardStep {
        switch plan {
        case .ready:
            if settings.proForwardConfirmDirect {
                return .confirmFirst(plan: plan)
            } else {
                return .commitImmediately(plan: plan)
            }
        case .cannotHideNames(let reason):
            return .unavailable(reason: reason)
        case .needsPremium:
            // Deliberately no direct commit and no confirm alert: hiding
            // rich-text sender names requires Premium, and the stock
            // Premium paywall/toast must be shown instead.
            return .showPremium(plan: plan)
        }
    }

    /// Whether the direct-forward button should be shown at all.
    /// It is hidden when the setting is off, and when the selection
    /// cannot hide names (a direct forward would be a plain forward
    /// mislabelled as Pro Forward).
    public static func showsDirectForwardButton(
        plan: SGProForwardPlan,
        settings: SGProForwardSettings
    ) -> Bool {
        guard settings.showDirectForwardButton else {
            return false
        }
        if case .cannotHideNames = plan {
            return false
        }
        return true
    }
}

/// Identity of a message's sender, for the Copy Sender Name action.
///
/// Android evidence: dex `TurboCopySender` (+ `TurboCopySenderDes`).
/// No equivalent action exists in stock iOS (verified by grep over
/// `submodules/TelegramUI/Sources/` and `Swiftgram/` on 2026-12-07:
/// no "copy sender" action). The wiring patch adds the context-menu
/// item; this type builds the exact text that goes on the pasteboard.
public struct SGSenderIdentity: Equatable {
    /// Display name as shown in the chat (peer display title).
    public var displayName: String
    /// Username without the leading "@", if the sender has one.
    public var username: String?
    /// Sender's user/channel id as text, for disambiguation. Optional:
    /// only included when the caller explicitly asks for it.
    public var peerIdText: String?

    public init(displayName: String, username: String? = nil, peerIdText: String? = nil) {
        self.displayName = displayName
        self.username = username
        self.peerIdText = peerIdText
    }

    /// The text copied by "Copy Sender Name": the display name, falling
    /// back to `@username` when there is no display name, and to the peer
    /// id text when there is neither. Never returns an empty string when
    /// any identifier is present.
    public var copyText: String {
        let trimmedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedName.isEmpty {
            return trimmedName
        }
        if let username = username, !username.isEmpty {
            return username.hasPrefix("@") ? username : "@\(username)"
        }
        return peerIdText ?? ""
    }

    /// Copy text with the username appended in parentheses, e.g.
    /// "Ada Lovelace (@ada)". Used only when the caller wants the
    /// disambiguated form; the plain `copyText` is the default.
    public var copyTextWithUsername: String {
        let base = copyText
        guard let username = username, !username.isEmpty,
              !base.contains(username) else {
            return base
        }
        let handle = username.hasPrefix("@") ? username : "@\(username)"
        return "\(base) (\(handle))"
    }
}
