import Foundation
import SGAppGroupIdentifier
import SGFavoriteMessages
import SGHiddenAccounts
import SGHiddenChats
import SGLogging
import SGSimpleSettings

/// Bridges `SGSimpleSettings` and the backup document.
///
/// Read path (export): typed accessors on `SGSimpleSettings.shared`, so the
/// exported values are exactly what the app is using right now.
///
/// Write path (import/reset): raw `UserDefaults` writes to the correct suite
/// (standard or the app-group suite), NOT the typed accessors. The typed
/// `@UserDefault` wrapper caches every value it reads and has no
/// invalidation API, so assigning through it after a raw write — or relying
/// on a raw write to show up through it — would leave the live app reading
/// stale values. A restore therefore requires a restart, exactly like most
/// toggles in `SGSettingsController` already do (`askForRestart`); the UI
/// says so and offers to restart. On relaunch the singleton re-reads the
/// restored values.
///
/// Suite map (from `SimpleSettings.swift`):
/// - App-group suite: `showRepostToStoryV2`, `legacyNotificationsFix`,
///   `pinnedMessageNotifications`, `mentionsAndRepliesNotifications`,
///   `hideAccountInNotifications`.
/// - Mirrored to the group suite by `didSet`: `sendLargePhotos`,
///   `outgoingPhotoQuality` (raw apply mirrors them by hand).
/// - Everything else: `UserDefaults.standard`.
///
/// Deliberately NOT snapshotted, applied or reset (see README.md):
/// `primaryUserId` (account identity), `regDateCache` (binary per-peer
/// data), `status` / `ephemeralStatus` (session state),
/// `translatorLogsExpiration` (transient 24 h debug flag), and — most
/// importantly — every hidden-chat / hidden-account / passcode key.
/// Audit 14 C1/C2: the hidden sets are READ here for exactly one
/// purpose — filtering identifier-bearing sections (favourite-message
/// tags, dialog categories) so a backup JSON can never contain a hidden
/// account id or hidden-chat peer id. They are never written, deleted,
/// logged or exported. Two identifier-keyed settings
/// (`lastAccountFolders`, `outgoingLanguageTranslation`) are excluded
/// from `entries` entirely for the same reason: their dictionary keys
/// embed account/peer ids.
/// Ghost flags are NOT in `entries` either: they live in the document's
/// own `ghost` section (see `snapshotGhostFlags`), read from the typed
/// `SGSimpleSettings` ghost properties.
public enum SGSettingsBackupSnapshot {

    public enum Kind {
        case bool
        case integer
        case double
        case string
        case stringArray
        case stringIntegerDictionary
        case stringStringDictionary
    }

    public struct Entry {
        public let key: String
        public let kind: Kind
        public let isGroupSuite: Bool
        /// Exported for information, ignored on import (the live value is
        /// computed, not stored). Currently only `bottomTabStyle`, whose
        /// setter is a no-op and which always reads `.ios`.
        public let isReadOnly: Bool
        public let read: () -> SGBackupValue

        public init(key: String, kind: Kind, isGroupSuite: Bool = false, isReadOnly: Bool = false, read: @escaping () -> SGBackupValue) {
            self.key = key
            self.kind = kind
            self.isGroupSuite = isGroupSuite
            self.isReadOnly = isReadOnly
            self.read = read
        }
    }

    /// The full table of backed-up settings. Add a row here (and only here)
    /// when Worker 3 / the ghost worker adds a setting that must survive a
    /// backup round-trip; the apply path derives its known-key set from
    /// this table, so the two can never drift apart.
    public static var entries: [Entry] {
        let s = SGSimpleSettings.shared
        return [
            Entry(key: "hidePhoneInSettings", kind: .bool) { .bool(s.hidePhoneInSettings) },
            Entry(key: "showTabNames", kind: .bool) { .bool(s.showTabNames) },
            Entry(key: "startTelescopeWithRearCam", kind: .bool) { .bool(s.startTelescopeWithRearCam) },
            Entry(key: "accountColorsSaturation", kind: .integer) { .integer(Int64(s.accountColorsSaturation)) },
            Entry(key: "uploadSpeedBoost", kind: .bool) { .bool(s.uploadSpeedBoost) },
            Entry(key: "downloadSpeedBoost", kind: .string) { .string(s.downloadSpeedBoost) },
            // Computed, read-only: always `.ios`, setter is a no-op.
            Entry(key: "bottomTabStyle", kind: .string, isReadOnly: true) { .string(s.bottomTabStyle) },
            Entry(key: "rememberLastFolder", kind: .bool) { .bool(s.rememberLastFolder) },
            // Audit 14 C1 (CRITICAL): `lastAccountFolders` is NOT backed
            // up. Its keys are account peer ids, so exporting it listed
            // every account that ever switched folders — including a
            // since-hidden account. Do not re-add without a
            // non-identifying representation. (Reset still clears it;
            // see `resetAll`.)
            Entry(key: "localDNSForProxyHost", kind: .bool) { .bool(s.localDNSForProxyHost) },
            Entry(key: "sendLargePhotos", kind: .bool) { .bool(s.sendLargePhotos) },
            Entry(key: "outgoingPhotoQuality", kind: .integer) { .integer(Int64(s.outgoingPhotoQuality)) },
            Entry(key: "storyStealthMode", kind: .bool) { .bool(s.storyStealthMode) },
            Entry(key: "canUseStealthMode", kind: .bool, isReadOnly: true) { .bool(s.canUseStealthMode) },
            // R4 fix (2026-12-07): these two real SGSimpleSettings Bool
            // properties were missing from the table, so a backup silently
            // dropped them (verified against SimpleSettings.swift: the
            // Keys cases and @UserDefault properties exist).
            Entry(key: "hideStories", kind: .bool) { .bool(s.hideStories) },
            Entry(key: "warnOnStoriesOpen", kind: .bool) { .bool(s.warnOnStoriesOpen) },
            Entry(key: "disableSwipeToRecordStory", kind: .bool) { .bool(s.disableSwipeToRecordStory) },
            Entry(key: "quickTranslateButton", kind: .bool) { .bool(s.quickTranslateButton) },
            // Audit 14 C1 (CRITICAL): `outgoingLanguageTranslation` is
            // NOT backed up. Its keys are "<accountId>:<peerId>", so a
            // per-chat choice made in a hidden chat exported that hidden
            // peer's id. Do not re-add. (Reset still clears it.)
            Entry(key: "hideReactions", kind: .bool) { .bool(s.hideReactions) },
            Entry(key: "showRepostToStory", kind: .bool) { .bool(s.showRepostToStory) },
            Entry(key: "showRepostToStoryV2", kind: .bool, isGroupSuite: true) { .bool(s.showRepostToStoryV2) },
            Entry(key: "contextShowSelectFromUser", kind: .bool) { .bool(s.contextShowSelectFromUser) },
            Entry(key: "contextShowSaveToCloud", kind: .bool) { .bool(s.contextShowSaveToCloud) },
            Entry(key: "contextShowRestrict", kind: .bool) { .bool(s.contextShowRestrict) },
            Entry(key: "contextShowHideForwardName", kind: .bool) { .bool(s.contextShowHideForwardName) },
            Entry(key: "contextShowReport", kind: .bool) { .bool(s.contextShowReport) },
            Entry(key: "contextShowReply", kind: .bool) { .bool(s.contextShowReply) },
            Entry(key: "contextShowPin", kind: .bool) { .bool(s.contextShowPin) },
            Entry(key: "contextShowSaveMedia", kind: .bool) { .bool(s.contextShowSaveMedia) },
            Entry(key: "contextShowMessageReplies", kind: .bool) { .bool(s.contextShowMessageReplies) },
            Entry(key: "contextShowJson", kind: .bool) { .bool(s.contextShowJson) },
            Entry(key: "disableScrollToNextChannel", kind: .bool) { .bool(s.disableScrollToNextChannel) },
            Entry(key: "disableScrollToNextTopic", kind: .bool) { .bool(s.disableScrollToNextTopic) },
            Entry(key: "disableChatSwipeOptions", kind: .bool) { .bool(s.disableChatSwipeOptions) },
            Entry(key: "disableDeleteChatSwipeOption", kind: .bool) { .bool(s.disableDeleteChatSwipeOption) },
            Entry(key: "disableGalleryCamera", kind: .bool) { .bool(s.disableGalleryCamera) },
            Entry(key: "disableGalleryCameraPreview", kind: .bool) { .bool(s.disableGalleryCameraPreview) },
            Entry(key: "disableSendAsButton", kind: .bool) { .bool(s.disableSendAsButton) },
            Entry(key: "disableSnapDeletionEffect", kind: .bool) { .bool(s.disableSnapDeletionEffect) },
            Entry(key: "stickerSize", kind: .integer) { .integer(Int64(s.stickerSize)) },
            Entry(key: "stickerTimestamp", kind: .bool) { .bool(s.stickerTimestamp) },
            Entry(key: "hideRecordingButton", kind: .bool) { .bool(s.hideRecordingButton) },
            Entry(key: "hideTabBar", kind: .bool) { .bool(s.hideTabBar) },
            Entry(key: "showProfileId", kind: .bool) { .bool(s.showProfileId) },
            Entry(key: "showDC", kind: .bool) { .bool(s.showDC) },
            Entry(key: "showCreationDate", kind: .bool) { .bool(s.showCreationDate) },
            Entry(key: "showRegDate", kind: .bool) { .bool(s.showRegDate) },
            Entry(key: "compactChatList", kind: .bool) { .bool(s.compactChatList) },
            Entry(key: "chatListLines", kind: .string) { .string(s.chatListLines) },
            Entry(key: "compactFolderNames", kind: .bool) { .bool(s.compactFolderNames) },
            Entry(key: "allChatsTitleLengthOverride", kind: .string) { .string(s.allChatsTitleLengthOverride) },
            Entry(key: "allChatsHidden", kind: .bool) { .bool(s.allChatsHidden) },
            Entry(key: "defaultEmojisFirst", kind: .bool) { .bool(s.defaultEmojisFirst) },
            Entry(key: "messageDoubleTapActionOutgoing", kind: .string) { .string(s.messageDoubleTapActionOutgoing) },
            Entry(key: "wideChannelPosts", kind: .bool) { .bool(s.wideChannelPosts) },
            Entry(key: "forceEmojiTab", kind: .bool) { .bool(s.forceEmojiTab) },
            Entry(key: "forceBuiltInMic", kind: .bool) { .bool(s.forceBuiltInMic) },
            Entry(key: "secondsInMessages", kind: .bool) { .bool(s.secondsInMessages) },
            Entry(key: "hideChannelBottomButton", kind: .bool) { .bool(s.hideChannelBottomButton) },
            Entry(key: "forceSystemSharing", kind: .bool) { .bool(s.forceSystemSharing) },
            Entry(key: "confirmCalls", kind: .bool) { .bool(s.confirmCalls) },
            Entry(key: "videoPIPSwipeDirection", kind: .string) { .string(s.videoPIPSwipeDirection) },
            Entry(key: "legacyNotificationsFix", kind: .bool, isGroupSuite: true) { .bool(s.legacyNotificationsFix) },
            Entry(key: "messageFilterKeywords", kind: .stringArray) { .stringArray(s.messageFilterKeywords) },
            Entry(key: "inputToolbar", kind: .bool) { .bool(s.inputToolbar) },
            Entry(key: "sendWithReturnKey", kind: .bool) { .bool(s.sendWithReturnKey) },
            Entry(key: "pinnedMessageNotifications", kind: .string, isGroupSuite: true) { .string(s.pinnedMessageNotifications) },
            Entry(key: "mentionsAndRepliesNotifications", kind: .string, isGroupSuite: true) { .string(s.mentionsAndRepliesNotifications) },
            Entry(key: "dismissedSGSuggestions", kind: .stringArray) { .stringArray(s.dismissedSGSuggestions) },
            Entry(key: "duckyAppIconAvailable", kind: .bool) { .bool(s.duckyAppIconAvailable) },
            Entry(key: "transcriptionBackend", kind: .string) { .string(s.transcriptionBackend) },
            Entry(key: "translationBackend", kind: .string) { .string(s.translationBackend) },
            Entry(key: "customAppBadge", kind: .string) { .string(s.customAppBadge) },
            Entry(key: "canUseNY", kind: .bool, isReadOnly: true) { .bool(s.canUseNY) },
            Entry(key: "nyStyle", kind: .string) { .string(s.nyStyle) },
            Entry(key: "wideTabBar", kind: .bool) { .bool(s.wideTabBar) },
            Entry(key: "tabBarSearchEnabled", kind: .bool) { .bool(s.tabBarSearchEnabled) },
            Entry(key: "videoControlsInFooter", kind: .bool) { .bool(s.videoControlsInFooter) },
            Entry(key: "combinedMediaViewer", kind: .bool) { .bool(s.combinedMediaViewer) },
            Entry(key: "hideAccountInNotifications", kind: .bool, isGroupSuite: true) { .bool(s.hideAccountInNotifications) },
            // Audit 14 M2: 23 landed settings that were missing from
            // backup AND reset. Kinds verified against the typed
            // properties in SimpleSettings.swift. None of these values
            // embed account/peer identifiers (`folderTabsCustomOrder`
            // holds folder-order tokens, no producer writes peer ids).
            Entry(key: "folderTabsShowOnBottom", kind: .bool) { .bool(s.folderTabsShowOnBottom) },
            Entry(key: "folderTabsStyle", kind: .string) { .string(s.folderTabsStyle) },
            Entry(key: "folderTabsSortOrder", kind: .string) { .string(s.folderTabsSortOrder) },
            Entry(key: "folderTabsCustomOrder", kind: .stringArray) { .stringArray(s.folderTabsCustomOrder) },
            Entry(key: "folderTabsHideTabs", kind: .bool) { .bool(s.folderTabsHideTabs) },
            Entry(key: "folderTabsHideOnScroll", kind: .bool) { .bool(s.folderTabsHideOnScroll) },
            Entry(key: "folderTabsChangeOnSwipe", kind: .bool) { .bool(s.folderTabsChangeOnSwipe) },
            Entry(key: "folderTabsInfiniteSwipe", kind: .bool) { .bool(s.folderTabsInfiniteSwipe) },
            Entry(key: "folderTabsMergeGroupsAndSupergroups", kind: .bool) { .bool(s.folderTabsMergeGroupsAndSupergroups) },
            Entry(key: "folderTabsHeight", kind: .double) { .double(s.folderTabsHeight) },
            Entry(key: "downloadSortOrder", kind: .string) { .string(s.downloadSortOrder) },
            Entry(key: "downloadListFilter", kind: .string) { .string(s.downloadListFilter) },
            Entry(key: "proForwardHideNamesDefault", kind: .bool) { .bool(s.proForwardHideNamesDefault) },
            Entry(key: "proForwardShowDirectButton", kind: .bool) { .bool(s.proForwardShowDirectButton) },
            Entry(key: "proForwardConfirmDirect", kind: .bool) { .bool(s.proForwardConfirmDirect) },
            Entry(key: "toastBannerPosition", kind: .string) { .string(s.toastBannerPosition) },
            Entry(key: "toastBannerMargin", kind: .double) { .double(s.toastBannerMargin) },
            Entry(key: "toastBannerType", kind: .string) { .string(s.toastBannerType) },
            Entry(key: "toastBannerTimeoutSeconds", kind: .double) { .double(s.toastBannerTimeoutSeconds) },
        ]
    }

    /// Settings keys whose values are percentages (0...100 sliders in
    /// `SGSettingsController`). Import clamps them instead of storing an
    /// out-of-range value; a warning is recorded when clamping happens.
    private static let percentageKeys: Set<String> = [
        "accountColorsSaturation", "outgoingPhotoQuality",
        // Audit 14 M3: stickerSize is a 0...100 percentage slider and
        // was the only unclamped integer; an out-of-range value crashed
        // the typed wrapper on every launch.
        "stickerSize",
    ]

    /// Audit 14 M3: sane ranges for imported doubles (folder-tab height
    /// is a 28...64 layout value; toast metrics are layout points /
    /// seconds). Out-of-range or non-finite values are clamped/skipped
    /// with a warning instead of being persisted raw.
    private static let clampedDoubleRanges: [String: ClosedRange<Double>] = [
        "folderTabsHeight": 28...64,
        "toastBannerMargin": 0...128,
        "toastBannerTimeoutSeconds": 0...60,
    ]

    /// Audit 14 M3: enum-backed string settings and their allowlists,
    /// derived from the `CaseIterable` enums in SimpleSettings.swift so
    /// the two can never drift. Unknown values are skipped on import.
    private static let enumStringAllowlists: [String: Set<String>] = [
        "downloadSpeedBoost": Set(SGSimpleSettings.DownloadSpeedBoostValues.allCases.map(\.rawValue)),
        "chatListLines": Set(SGSimpleSettings.ChatListLines.allCases.map(\.rawValue)),
        "messageDoubleTapActionOutgoing": Set(SGSimpleSettings.MessageDoubleTapAction.allCases.map(\.rawValue)),
        "videoPIPSwipeDirection": Set(SGSimpleSettings.VideoPIPSwipeDirection.allCases.map(\.rawValue)),
        "pinnedMessageNotifications": Set(SGSimpleSettings.PinnedMessageNotificationsSettings.allCases.map(\.rawValue)),
        "mentionsAndRepliesNotifications": Set(SGSimpleSettings.MentionsAndRepliesNotificationsSettings.allCases.map(\.rawValue)),
        "transcriptionBackend": Set(SGSimpleSettings.TranscriptionBackend.allCases.map(\.rawValue)),
        "translationBackend": Set(SGSimpleSettings.TranslationBackend.allCases.map(\.rawValue)),
        "nyStyle": Set(SGSimpleSettings.NYStyle.allCases.map(\.rawValue)),
        "allChatsTitleLengthOverride": Set(SGSimpleSettings.AllChatsTitleLengthOverride.allCases.map(\.rawValue)),
    ]

    /// Keys mirrored into the app-group suite by the typed accessors'
    /// `didSet` (see `SimpleSettings.swift`). Raw apply must mirror them
    /// by hand or the share extension / notification service reads stale
    /// values.
    private static let mirroredToGroupKeys: Set<String> = [
        "sendLargePhotos", "outgoingPhotoQuality",
    ]

    private static func groupDefaults() -> UserDefaults? {
        return UserDefaults(suiteName: sgAppGroupIdentifier())
    }

    // MARK: - Hidden-identifier filtering (audit 14 C1/C2)

    /// The set of peer identifiers that must never appear in a backup
    /// file, in both encodings producers use: the packed
    /// `PeerId.toInt64()` form `HiddenChatStore` stores, and the raw
    /// peer-id value (`_internalGetInt64Value()`) some producers store.
    /// Filtering both can drop a visible peer whose raw id collides
    /// with a hidden peer's raw id in another namespace — privacy over
    /// completeness, deliberately.
    ///
    /// `determinable == false` means a hidden-chats passcode is set and
    /// the session is locked, so the encrypted hidden lists read as
    /// empty and CANNOT be trusted. Callers must then strip every peer
    /// reference rather than export unfiltered (an empty set while
    /// locked is exactly how hidden chats used to leak).
    struct HiddenPeerFilter {
        var identifiers: Set<Int64>
        var determinable: Bool

        func allows(peerId: Int64) -> Bool {
            return self.determinable && !self.identifiers.contains(peerId)
        }
    }

    static func hiddenPeerFilter() -> HiddenPeerFilter {
        let manager = HiddenChatPasscodeManager.shared
        if manager.hasPasscode && !manager.isSessionUnlocked {
            return HiddenPeerFilter(identifiers: [], determinable: false)
        }
        var identifiers = Set<Int64>()
        // One hidden store per account, keyed `sgHiddenChats.<accountId>`
        // in the app-group suite (HiddenChatStore.key(forAccountId:)).
        // The backup has no single account context (dialog categories
        // are account-agnostic), so union every account's hidden set.
        // Account ids parsed here are used only to construct the stores;
        // they are never exported or logged.
        if let defaults = groupDefaults() {
            let prefix = "sgHiddenChats."
            for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
                guard let accountId = Int64(key.dropFirst(prefix.count)) else {
                    continue
                }
                let store = HiddenChatStore(accountId: accountId, cryptor: manager.cryptor)
                for packed in store.hiddenPeerIdSet() {
                    identifiers.insert(packed)
                    identifiers.insert(rawPeerIdValue(fromPacked: packed))
                }
            }
        }
        return HiddenPeerFilter(identifiers: identifiers, determinable: true)
    }

    /// Inverse of Postbox `PeerId.toInt64()` packing, returning the raw
    /// `PeerId.Id` value. Mirrors `PeerId.init(_:)` in
    /// submodules/Postbox/Sources/Peer.swift; replicated here because
    /// this module must not import Postbox.
    private static func rawPeerIdValue(fromPacked packed: Int64) -> Int64 {
        let data = UInt64(bitPattern: packed)
        let namespaceBits = (data >> 32) & 0x7
        let idLowBits = data & 0xffffffff
        let idHighBits = ((data >> 35) & 0xffffffff) << 32
        if idHighBits == 0 && namespaceBits == 3 {
            return Int64(Int32(bitPattern: UInt32(idLowBits)))
        }
        return Int64(bitPattern: idHighBits | idLowBits)
    }

    // MARK: - Export

    public static func snapshotDocument() -> SGSettingsBackupDocument {
        var settings: [String: SGBackupValue] = [:]
        settings.reserveCapacity(entries.count)
        for entry in entries {
            settings[entry.key] = entry.read()
        }

        let exportedFromVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String

        return SGSettingsBackupDocument(
            exportedAt: Date(),
            exportedFromVersion: exportedFromVersion,
            settings: settings,
            ghost: snapshotGhostFlags(),
            favoriteMessages: snapshotFavoriteMessages(),
            dialogCategories: snapshotDialogCategories()
        )
    }

    /// Ghost flags, read from the typed `SGSimpleSettings` properties.
    /// Always present: the properties have registered `false` defaults,
    /// so an untouched install exports four `false`s rather than omitting
    /// the section (and an import always writes all four back, so a
    /// restore reproduces the exact stored state, including sub-toggles
    /// kept while the master switch was off).
    public static func snapshotGhostFlags() -> SGSettingsBackupGhostFlags {
        let s = SGSimpleSettings.shared
        return SGSettingsBackupGhostFlags(
            ghostModeEnabled: s.ghostModeEnabled,
            ghostSecretlyRead: s.ghostSecretlyRead,
            ghostHideOnlineStatus: s.ghostHideOnlineStatus,
            ghostHideTyping: s.ghostHideTyping
        )
    }

    /// Favourite messages, via the registered provider (`nil` when Worker
    /// 13's store is not linked yet — the section is then omitted from the
    /// export rather than exported as an empty section that would wipe
    /// categories on a later import).
    public static func snapshotFavoriteMessages() -> FavoriteMessagesBackupSchema.Backup? {
        guard let provider = SGSettingsBackupProviders.favoriteMessageCategoriesProvider else {
            return nil
        }
        // Audit 14 C2: a provider for a hidden account (e.g. registered
        // before the account was hidden / switched away from) must not
        // export at all — the section carries that account's id.
        if SGHiddenAccounts.shared.isAccountHidden(provider.sgFavoriteMessagesAccountId) {
            SGLogger.shared.log("SGSettingsBackup", "Favourite-message section omitted: provider account is hidden.")
            return nil
        }
        var backup = provider.sgExportFavoriteMessages()
        // Audit 14 C2: drop tags referencing hidden chats. While the
        // hidden-chats passcode session is locked the hidden set is
        // indeterminable, so drop every tag rather than risk a leak.
        let filter = hiddenPeerFilter()
        let before = backup.tags.count
        backup.tags = backup.tags.filter { filter.allows(peerId: $0.peerId) }
        if backup.tags.count != before {
            SGLogger.shared.log("SGSettingsBackup", "Omitted \(before - backup.tags.count) favourite-message tag(s) referencing hidden chats from the backup.")
        }
        return backup
    }

    /// Audit D10-13: returns `nil` (section omitted = leave the stored
    /// list alone on import) when no dialog-category store exists yet.
    /// Returning `[]` was wipe-shaped: import semantics treat an empty
    /// list as "replace with nothing", so a backup exported before the
    /// store existed would wipe a future real store.
    public static func snapshotDialogCategories() -> [SGDialogCategory]? {
        guard let data = UserDefaults.standard.data(forKey: SGDialogCategory.userDefaultsKey) else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        do {
            let categories = try decoder.decode([SGDialogCategory].self, from: data)
            // Audit 14 C2: dialog categories carry raw peerIds; strip
            // hidden peers (and every peerId while the hidden set is
            // indeterminable because the passcode session is locked).
            let filter = hiddenPeerFilter()
            return categories.map { category in
                var category = category
                category.peerIds = category.peerIds.filter { filter.allows(peerId: $0) }
                return category
            }
        } catch {
            // Unreadable store: omit the section rather than exporting a
            // wipe-shaped empty list (D10-13).
            SGLogger.shared.log("SGSettingsBackup", "Stored dialog categories unreadable, omitting section: \(error)")
            return nil
        }
    }

    // MARK: - Import

    /// Applies a validated document. Settings merge: only keys present in
    /// the file are written, the rest keep their current values (so a file
    /// from an older build predating a setting does not reset it).
    /// Categories replace: a category list in the file replaces the stored
    /// list wholesale, including an empty list (Android restore semantics).
    /// Returns a result describing exactly what happened; never throws for
    /// bad values — those are skipped and counted.
    public static func apply(_ document: SGSettingsBackupDocument, warnings: [String] = []) -> SGSettingsBackupApplyResult {
        var result = SGSettingsBackupApplyResult(warnings: warnings)
        let byKey: [String: Entry] = Dictionary(uniqueKeysWithValues: entries.map { ($0.key, $0) })

        for (key, value) in document.settings {
            guard let entry = byKey[key] else {
                result.settingsSkippedUnknownKey += 1
                continue
            }
            guard !entry.isReadOnly else {
                result.settingsSkippedReadOnly += 1
                continue
            }
            guard var plistValue = coercedPlistValue(value, for: entry.kind) else {
                result.settingsSkippedWrongType += 1
                SGLogger.shared.log("SGSettingsBackup", "Skipped setting \(key): wrong type \(value)")
                continue
            }
            if percentageKeys.contains(key), let intValue = plistValue as? Int {
                let clamped = min(100, max(0, intValue))
                if clamped != intValue {
                    result.warnings.append("Clamped \(key) from \(intValue) to \(clamped).")
                    plistValue = clamped
                }
            }
            // Audit 14 M3: import validation. A crafted file must not
            // persist a value the typed accessors cannot read back
            // (Int32 overflow crashed every launch), an unknown enum
            // string, a non-finite/out-of-range double, or unbounded
            // collections. Violations skip the key with a warning.
            if case .integer = value, let intValue = plistValue as? Int, Int32(exactly: intValue) == nil {
                result.settingsSkippedWrongType += 1
                result.warnings.append("Skipped \(key): integer out of range.")
                continue
            }
            if entry.kind == .double, let doubleValue = plistValue as? Double {
                guard doubleValue.isFinite else {
                    result.settingsSkippedWrongType += 1
                    result.warnings.append("Skipped \(key): non-finite number.")
                    continue
                }
                if let range = clampedDoubleRanges[key], !range.contains(doubleValue) {
                    let clamped = min(range.upperBound, max(range.lowerBound, doubleValue))
                    result.warnings.append("Clamped \(key) from \(doubleValue) to \(clamped).")
                    plistValue = clamped
                }
            }
            if let stringValue = plistValue as? String {
                if stringValue.count > 1024 {
                    result.settingsSkippedWrongType += 1
                    result.warnings.append("Skipped \(key): string too long.")
                    continue
                }
                if let allowlist = enumStringAllowlists[key], !allowlist.contains(stringValue) {
                    result.settingsSkippedWrongType += 1
                    result.warnings.append("Skipped \(key): unknown value.")
                    continue
                }
            }
            if let arrayValue = plistValue as? [String],
               arrayValue.count > 1000 || arrayValue.contains(where: { $0.count > 1024 }) {
                result.settingsSkippedWrongType += 1
                result.warnings.append("Skipped \(key): list too large.")
                continue
            }
            let defaults = entry.isGroupSuite ? (groupDefaults() ?? .standard) : .standard
            defaults.set(plistValue, forKey: key)
            if mirroredToGroupKeys.contains(key) {
                groupDefaults()?.set(plistValue, forKey: key)
            }
            result.settingsApplied += 1
        }

        if let ghost = document.ghost {
            // Raw writes (see the header comment): the typed accessors
            // cache, so these take effect after a restart, like the
            // settings above. Keys are the `SGSimpleSettings.Keys` raw
            // values. G-A (2026-12-07): the ghost flags live in the
            // app-group suite, NOT standard — a restore that wrote them
            // to standard would be invisible to the typed properties
            // yet could pin GhostReadGate closed via its OR-read of both
            // stores. Write the group suite (falling back to standard
            // only if the suite is unreachable) and remove any stale
            // standard keys.
            // Audit 14 L1: only remove the standard keys when the
            // group suite was actually written; on the nil-suite
            // fallback the standard writes ARE the restore and removing
            // them would erase it while reporting success.
            if let defaults = groupDefaults() {
                defaults.set(ghost.ghostModeEnabled, forKey: "ghostModeEnabled")
                defaults.set(ghost.ghostSecretlyRead, forKey: "ghostSecretlyRead")
                defaults.set(ghost.ghostHideOnlineStatus, forKey: "ghostHideOnlineStatus")
                defaults.set(ghost.ghostHideTyping, forKey: "ghostHideTyping")
                UserDefaults.standard.removeObject(forKey: "ghostModeEnabled")
                UserDefaults.standard.removeObject(forKey: "ghostSecretlyRead")
                UserDefaults.standard.removeObject(forKey: "ghostHideOnlineStatus")
                UserDefaults.standard.removeObject(forKey: "ghostHideTyping")
            } else {
                UserDefaults.standard.set(ghost.ghostModeEnabled, forKey: "ghostModeEnabled")
                UserDefaults.standard.set(ghost.ghostSecretlyRead, forKey: "ghostSecretlyRead")
                UserDefaults.standard.set(ghost.ghostHideOnlineStatus, forKey: "ghostHideOnlineStatus")
                UserDefaults.standard.set(ghost.ghostHideTyping, forKey: "ghostHideTyping")
                result.warnings.append("App-group defaults unavailable; ghost flags were written to standard defaults.")
            }
            result.ghostApplied = true
        }

        if let favoriteMessages = document.favoriteMessages {
            if let provider = SGSettingsBackupProviders.favoriteMessageCategoriesProvider {
                if provider.sgFavoriteMessagesAccountId != favoriteMessages.accountId {
                    result.favoriteMessageCategoriesSkipped = favoriteMessages.categories.count
                    result.skippedSections.append("Favourite-message categories were not imported: this backup belongs to a different account.")
                } else if provider.sgImportFavoriteMessages(favoriteMessages) {
                    result.favoriteMessageCategoriesApplied = favoriteMessages.categories.count
                    result.favoriteMessageTagsApplied = favoriteMessages.tags.count
                } else {
                    result.favoriteMessageCategoriesSkipped = favoriteMessages.categories.count
                    result.warnings.append("Favourite-message categories could not be imported: the section version is newer than this build understands.")
                }
            } else {
                result.favoriteMessageCategoriesSkipped = favoriteMessages.categories.count
                result.skippedSections.append("Favourite-message categories were validated but not imported: the favourite-messages store (Worker 13) is not linked yet.")
            }
        }

        // Dialog categories replace wholesale, including an explicitly
        // empty list — but only when the section is present in the file
        // (R4 fix: `dialogCategories` is optional in the document, so a
        // file that omits the section leaves the stored categories alone
        // instead of wiping them).
        if let dialogCategories = document.dialogCategories {
            // Audit 14 C2 (import side): never resurrect references to
            // currently-hidden chats from an old/hand-edited file, and
            // strip every peerId while the hidden set is indeterminable
            // (passcode session locked). Restore must never unhide.
            let filter = hiddenPeerFilter()
            let filteredCategories = dialogCategories.map { category -> SGDialogCategory in
                var category = category
                category.peerIds = category.peerIds.filter { filter.allows(peerId: $0) && $0 != 0 }
                return category
            }
            do {
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .secondsSince1970
                let data = try encoder.encode(filteredCategories)
                UserDefaults.standard.set(data, forKey: SGDialogCategory.userDefaultsKey)
                result.dialogCategoriesApplied = filteredCategories.count
            } catch {
                result.dialogCategoriesSkipped = dialogCategories.count
                result.warnings.append("Dialog categories could not be imported: \(error.localizedDescription)")
            }
        }

        SGSimpleSettings.shared.synchronizeShared()
        // Audit 14 M6: flush standard defaults too — the restart offer
        // calls exit(0), which must not race cfprefsd and lose the
        // restore it is meant to apply.
        UserDefaults.standard.synchronize()
        SGLogger.shared.log(
            "SGSettingsBackup",
            "Applied backup: \(result.settingsApplied) settings, ghost=\(result.ghostApplied), fm=\(result.favoriteMessageCategoriesApplied), dialogs=\(result.dialogCategoriesApplied), skipped unknown=\(result.settingsSkippedUnknownKey) wrong-type=\(result.settingsSkippedWrongType) read-only=\(result.settingsSkippedReadOnly)"
        )
        return result
    }

    private static func coercedPlistValue(_ value: SGBackupValue, for kind: Kind) -> Any? {
        switch (value, kind) {
        case let (.bool(v), .bool):
            return v
        case let (.integer(v), .integer):
            return Int(v)
        case let (.double(v), .double):
            return v
        case let (.integer(v), .double):
            return Double(v)
        case let (.string(v), .string):
            return v
        case let (.stringArray(v), .stringArray):
            return v
        case let (.stringIntegerDictionary(v), .stringIntegerDictionary):
            return v.mapValues { Int($0) }
        case let (.stringStringDictionary(v), .stringStringDictionary):
            return v
        default:
            return nil
        }
    }

    // MARK: - Reset

    /// Restores every backed-up setting to its registered default (Android
    /// `TurboResetSetting` / KRGram "Reset all … settings, favorite
    /// messages, all categories, etc."). Implemented by removing the keys,
    /// so `register(defaults:)` takes over again on next launch.
    ///
    /// What reset does NOT touch, by design: hidden chats / hidden
    /// accounts / passcodes / lock state (passcode-gated, owned by the
    /// hidden-chats worker), account identity (`primaryUserId`), the
    /// registration-date cache, session state and transient debug flags.
    /// Callers must confirm with the user first — this is destructive —
    /// and must tell the user a restart is required.
    public static func resetAll() {
        for entry in entries {
            UserDefaults.standard.removeObject(forKey: entry.key)
            if entry.isGroupSuite {
                groupDefaults()?.removeObject(forKey: entry.key)
            }
            if mirroredToGroupKeys.contains(entry.key) {
                groupDefaults()?.removeObject(forKey: entry.key)
            }
        }
        for key in ["ghostModeEnabled", "ghostSecretlyRead", "ghostHideOnlineStatus", "ghostHideTyping"] {
            UserDefaults.standard.removeObject(forKey: key)
            // G-A: ghost flags live in the app-group suite; a reset that
            // only cleared standard would leave them in place.
            groupDefaults()?.removeObject(forKey: key)
        }
        UserDefaults.standard.removeObject(forKey: SGDialogCategory.userDefaultsKey)
        // Audit 14 C1: these identifier-keyed dicts are excluded from
        // backup export, but Reset must still clear them or "reset all
        // settings" would leave per-account/per-chat state behind.
        // Audit D10-02/D10-14/D10-19: legacy dual-store keys and deleted
        // dead keys must not survive a reset (they are migrated/deleted
        // at launch, but a reset must be complete on its own).
        for legacyKey in ["sg.folderTabs.showOnBottom", "sg.folderTabs.style", "sg.folderTabs.sortOrder", "sg.folderTabs.customOrder", "sg.folderTabs.hideTabs", "sg.folderTabs.hideOnScroll", "sg.folderTabs.changeOnSwipe", "sg.folderTabs.infiniteSwipe", "sg.folderTabs.mergeGroupsAndSupergroups", "sg.folderTabs.tabHeight", "sg.downloadManager.sortOrder", "sg.downloadManager.filter", "sg.proForward.hideNamesDefault", "sg.proForward.showDirectForwardButton", "sg.proForward.confirmDirectForwarding", "sg.toastBanner.json", "toastBannerPaddingHorizontal", "toastBannerPaddingVertical", "toastBannerTextSize", "unreadCountOnlyUnmuted"] {
            UserDefaults.standard.removeObject(forKey: legacyKey)
        }
        UserDefaults.standard.removeObject(forKey: "lastAccountFolders")
        UserDefaults.standard.removeObject(forKey: "outgoingLanguageTranslation")
        SGSettingsBackupProviders.favoriteMessageCategoriesProvider?.sgResetFavoriteMessages()
        SGSimpleSettings.shared.synchronizeShared()
        UserDefaults.standard.synchronize()
        SGLogger.shared.log("SGSettingsBackup", "Reset all backed-up settings to defaults.")
    }
}

/// The Worker 13 seam, in Worker 13's own types
/// (`FavoriteMessagesBackupSchema.Backup` — see
/// `SGFavoriteMessages/Sources/FavoriteMessagesBackupSchema.swift`, which
/// names this module as the owner of the backup file and restore policy).
/// The favourite-messages store registers itself once at startup via
/// `SGFavoriteMessagesBackupAdapter` (one line, at the place that creates
/// the per-account `FavoriteMessagesStore`); until it does, the
/// favourite-messages section is omitted on export and reported as
/// skipped on import. The provider is held strongly (audit 14 M1):
/// the documented one-line registration retains the adapter nowhere else.
///
/// Merge policy (decided policy: REPLACE, not merge-by-id — a restore
/// that kept local categories not present in the file would silently
/// resurrect categories the user deleted before exporting): restore
/// REPLACES via `FavoriteMessagesStore.replaceDocument(_:)`
/// (tags pointing at unknown categories are pruned by the store). A
/// merge-by-id variant is possible later using the same primitives, but
/// a restore that kept local categories not present in the file would
/// silently resurrect categories the user deleted before exporting.
public protocol SGFavoriteMessageCategoriesProvider: AnyObject {
    /// The account this provider's store belongs to. Restoring a backup
    /// whose `accountId` differs is refused (Worker 13's recommendation)
    /// — message references belong to the original account's Saved
    /// Messages, and silently re-scoping them would tag the wrong
    /// account's messages.
    var sgFavoriteMessagesAccountId: Int64 { get }
    func sgExportFavoriteMessages() -> FavoriteMessagesBackupSchema.Backup
    /// Returns `false` when the section cannot be imported (e.g. its
    /// `sgFavoriteMessagesBackupVersion` is newer than this build).
    func sgImportFavoriteMessages(_ backup: FavoriteMessagesBackupSchema.Backup) -> Bool
    func sgResetFavoriteMessages()
}

public enum SGSettingsBackupProviders {
    // Audit 14 M1: STRONG box. The documented registration
    // (`... = SGFavoriteMessagesBackupAdapter(...)`) retained the
    // adapter nowhere else, so a weak box read nil immediately and the
    // FM section was silently inert. The adapter retains the
    // per-account store, which the FM registry already retains for the
    // process lifetime, so strong retention adds no new lifetime.
    // Still a single provider (not per-account): registration must be
    // refreshed on account switch by the integrator — see report.
    private final class Box {
        var provider: (any SGFavoriteMessageCategoriesProvider)?
    }

    private static let box = Box()

    public static var favoriteMessageCategoriesProvider: (any SGFavoriteMessageCategoriesProvider)? {
        get { box.provider }
        set { box.provider = newValue }
    }
}
