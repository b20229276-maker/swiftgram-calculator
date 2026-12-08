import Foundation

/// English fallback strings for the new Pro Forward / chat-list / banner
/// actions introduced by this module.
///
/// These are fallbacks only. The wiring sites should prefer
/// `PresentationStrings` (stock strings such as
/// `Conversation_ForwardOptions_HideSendersName`) and `SGStrings` where a
/// localised string exists, and use these constants only for strings that
/// have no stock equivalent (Pro Forward, Copy Sender Name, Direct
/// Forward). Do not invent localised variants here.
public enum SGProForwardStrings {
    /// Android evidence: ARSC `0x7f10115f` "Pro Forward".
    public static let proForwardTitle = "Pro Forward"
    /// Android evidence: "Subscribers/Members won't see they were forwarded".
    public static let proForwardSubtitle = "Subscribers/Members won't see they were forwarded"
    /// Android evidence: "Show direct forward button".
    public static let directForwardTitle = "Forward Directly"
    /// Android evidence: "Confirm Direct Forwarding".
    public static let confirmDirectForwardTitle = "Forward without showing the sender's name?"
    public static let confirmDirectForwardAction = "Forward"
    /// Android evidence: dex `TurboCopySender` (+ `TurboCopySenderDes`).
    public static let copySenderNameTitle = "Copy Sender Name"
    public static let copySenderNameDone = "Sender name copied"
    public static let proForwardDone = "Forwarded without sender name"
    public static let proForwardNeedsPremiumTitle = "Hide Sender Name Needs Premium"
    public static let proForwardNeedsPremiumText = "Subscribe to Telegram Premium to forward formatted messages without the sender's name."
    public static let goToProfileTitle = "View Profile"
    public static let userMediaTitle = "Shared Media"
    public static let userMessagesTitle = "Messages from This User"
    public static let goToMessageTitle = "Go to Message"
    public static let unreadOnlyTitle = "Unread Only"
    /// Menu label discloses the side effect (audit D10-08): Unread Only
    /// is backed by a real synced folder, visible on other devices.
    public static let unreadOnlyMenuTitle = "Unread Only (synced folder)"
}
