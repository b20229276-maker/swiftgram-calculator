import Foundation

/// The outbound chat-activity kinds the client can broadcast to peers.
///
/// This mirrors `PeerInputActivity` (`submodules/TelegramCore/Sources/State/
/// PeerInputActivity.swift`) case-for-case, without importing TelegramCore:
/// this module is deliberately dependency-light (Foundation +
/// SGSimpleSettings only) so the ghost gate can be used from TelegramUI,
/// TelegramCallsUI and TelegramCore patch sites alike. The mapping from a
/// `PeerInputActivity` to a `GhostActivityKind` lives in the patch that
/// applies the gate (see `analysis/patches/w6-*.patch.txt`); keep the two
/// enums in sync when TelegramCore adds a case.
///
/// Every case maps to a `messages.setTyping` `SendMessageAction` (see
/// `actionFromActivity` in `ManagedLocalInputActivities.swift`), except
/// secret chats, which use `messages.setEncryptedTyping` for `.typingText`.
/// "Sending" in the Android spec ("typing, sending, recording etc...") is
/// the uploading family: `.uploadingPhoto`, `.uploadingVideo`,
/// `.uploadingFile`, `.uploadingInstantVideo`.
public enum GhostActivityKind: Equatable {
    /// Text typing in the composer (`sendMessageTypingAction`).
    case typingText
    /// Voice-message recording (`sendMessageRecordAudioAction`).
    case recordingVoice
    /// Instant-video (round video) recording (`sendMessageRecordRoundAction`).
    case recordingInstantVideo
    /// Photo upload in progress (`sendMessageUploadPhotoAction`).
    case uploadingPhoto
    /// Video upload in progress (`sendMessageUploadVideoAction`).
    case uploadingVideo
    /// Document/file upload in progress (`sendMessageUploadDocumentAction`).
    case uploadingFile
    /// Instant-video upload in progress (`sendMessageUploadRoundAction`).
    case uploadingInstantVideo
    /// Playing a game (`sendMessageGamePlayAction`). No local producer exists
    /// today — it is only ever received from peers — but it is listed so a
    /// future producer is gated by default.
    case playingGame
    /// Browsing the sticker/GIF panel (`sendMessageChooseStickerAction`).
    case choosingSticker
    /// Tapping an interactive emoji (`sendMessageEmojiInteraction`).
    case interactingWithEmoji
    /// Having seen an interactive-emoji interaction play
    /// (`sendMessageEmojiInteractionSeen`). Sent only after the animation was
    /// actually observed on screen (see `ChatControllerLoadDisplayNode`).
    case seeingEmojiInteraction
    /// Speaking in a group call (`speakingInGroupCallAction`). You are
    /// already visible as a call participant while this is active, so hiding
    /// it only hides the speaking indicator — but it is still a
    /// `messages.setTyping` broadcast, so it is suppressed uniformly.
    case speakingInGroupCall
}
