import Foundation
import SGAppGroupIdentifier
import SGLogging

let APP_GROUP_IDENTIFIER = sgAppGroupIdentifier()

public class SGSimpleSettings {
    
    public static let shared = SGSimpleSettings()
    
    private var ghostDefaultsObserver: NSObjectProtocol?
    
    private init() {
        setDefaultValues()
        migrate()
        preCacheValues()
        // Audit 04-BUG-3 / 17-B1: raw writers in this process (settings
        // backup restore / reset) write UserDefaults directly, behind the
        // @UserDefault caches. Invalidate the ghost/story caches on any
        // defaults change so typed reads (settings UI) follow the stored
        // values without a relaunch. Enforcement gates additionally read
        // live (see liveGhostBool below), which also covers other
        // processes where this notification may not fire.
        ghostDefaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.invalidateGhostFlagCaches()
        }
    }
    
    private func invalidateGhostFlagCaches() {
        _ghostModeEnabled.invalidateCache()
        _ghostSecretlyRead.invalidateCache()
        _ghostHideOnlineStatus.invalidateCache()
        _ghostHideTyping.invalidateCache()
        _storyStealthMode.invalidateCache()
        _canUseStealthMode.invalidateCache()
    }
    
    // MARK: - Live (uncached) ghost/story flag reads — audit 17-B1
    
    /// Fresh read of a ghost flag from the app-group suite, bypassing the
    /// @UserDefault cache. The group suite wins when it holds an explicit
    /// value (the normal case after migration / toggle / backup restore);
    /// otherwise `.standard` is consulted (pre-migration state, or the
    /// suite was unreachable when the toggle was written and the typed
    /// property fell back to `.standard`). An explicit group `false`
    /// therefore overrides a stale standard `true` — no OR-pin
    /// (audit 03 item 24) — while a flag that only exists in `.standard`
    /// is still honoured fail-safe.
    public static func liveGhostBool(for key: Keys) -> Bool {
        // Route through sgAppGroupUserDefaults(): a bare suiteName lookup
        // is non-nil even without the app-group entitlement, so reads
        // would hit a void suite and ghost could silently read off under
        // shared/free-cert signing. The helper returns the suite only
        // when the group container is reachable, else .standard (where
        // the typed properties below also write in that case). Explicit
        // suite value still wins; otherwise .standard is consulted.
        let groupDefaults = sgAppGroupUserDefaults()
        if groupDefaults.object(forKey: key.rawValue) != nil {
            return groupDefaults.bool(forKey: key.rawValue)
        }
        return UserDefaults.standard.bool(forKey: key.rawValue)
    }
    
    public static var liveGhostModeEnabled: Bool { liveGhostBool(for: .ghostModeEnabled) }
    public static var liveIsGhostSecretlyReadActive: Bool {
        liveGhostBool(for: .ghostModeEnabled) && liveGhostBool(for: .ghostSecretlyRead)
    }
    public static var liveIsGhostHideOnlineActive: Bool {
        liveGhostBool(for: .ghostModeEnabled) && liveGhostBool(for: .ghostHideOnlineStatus)
    }
    public static var liveIsGhostHideTypingActive: Bool {
        liveGhostBool(for: .ghostModeEnabled) && liveGhostBool(for: .ghostHideTyping)
    }
    /// Story flags are stored in `.standard` (typed properties below);
    /// read them raw so backup-restore writes are seen immediately.
    /// `canUseStealthMode` defaults to `false` (audit 06-F4), matching the
    /// server scheme, so a missing key correctly reads as unavailable.
    public static var liveStoryStealthMode: Bool {
        UserDefaults.standard.bool(forKey: Keys.storyStealthMode.rawValue)
    }
    public static var liveCanUseStealthMode: Bool {
        UserDefaults.standard.bool(forKey: Keys.canUseStealthMode.rawValue)
    }
    
    private func setDefaultValues() {
        UserDefaults.standard.register(defaults: SGSimpleSettings.defaultValues)
        // Just in case group defaults will be nil
        UserDefaults.standard.register(defaults: SGSimpleSettings.groupDefaultValues)
        if let groupUserDefaults = UserDefaults(suiteName: APP_GROUP_IDENTIFIER) {
            groupUserDefaults.register(defaults: SGSimpleSettings.groupDefaultValues)
        }
    }
    
    private func migrate() {
        if !Bundle.main.bundlePath.hasSuffix(".appex"), let defaults = UserDefaults(suiteName: APP_GROUP_IDENTIFIER) {
            defaults.set(self.sendLargePhotos, forKey: Keys.sendLargePhotos.rawValue)
            defaults.set(self.outgoingPhotoQuality, forKey: Keys.outgoingPhotoQuality.rawValue)
        }
        // Ghost Mode flags (G-A): mirror to the app-group suite so extension
        // processes (Siri intents, notification service) see them. One-time
        // migration, main-app only (an extension's .standard is its own):
        // if the group suite has no explicit value for a key, copy the
        // standard value over; then REMOVE the standard keys. The removal is
        // REQUIRED, not cleanup: GhostReadGate OR-reads both stores, so a
        // stale standard `true` left behind would pin the gate closed forever
        // even after the user turns ghost off in the group suite. The flag is
        // only set once the group suite was reachable, so a launch without
        // it retries the migration instead of skipping it forever.
        let ghostMigrationKey = "migrated_ghostFlagsToAppGroup"
        // Calculator build (deep-03 H2): UserDefaults(suiteName:) is non-nil
        // even when the app-group entitlement is missing, and writes to an
        // unentitled suite are not persisted to the shared container. The
        // migration below REMOVES the standard keys and sets the migrated
        // flag, so running it against a void suite destroys the ghost
        // flags permanently. Gate on the real entitlement test (container
        // reachable); without it, leave source values untouched and retry
        // on a later launch that has the group.
        if !Bundle.main.bundlePath.hasSuffix(".appex"), !UserDefaults.standard.bool(forKey: ghostMigrationKey), sgAppGroupContainerIsAvailable(), let groupUserDefaults = UserDefaults(suiteName: APP_GROUP_IDENTIFIER) {
            for key in [Keys.ghostModeEnabled, Keys.ghostSecretlyRead, Keys.ghostHideOnlineStatus, Keys.ghostHideTyping] {
                if groupUserDefaults.object(forKey: key.rawValue) == nil {
                    groupUserDefaults.set(UserDefaults.standard.bool(forKey: key.rawValue), forKey: key.rawValue)
                }
                UserDefaults.standard.removeObject(forKey: key.rawValue)
            }
            UserDefaults.standard.set(true, forKey: ghostMigrationKey)
            SGLogger.shared.log("SGSimpleSettings", "Migrated ghost flags to app-group suite.")
        }
        let showRepostToStoryMigrationKey = "migrated_\(Keys.showRepostToStory.rawValue)"
        // Same deep-03 H2 guard: do not mark migrated against a void suite.
        if sgAppGroupContainerIsAvailable(), let groupUserDefaults = UserDefaults(suiteName: APP_GROUP_IDENTIFIER) {
            if !groupUserDefaults.bool(forKey: showRepostToStoryMigrationKey) {
                self.showRepostToStoryV2 = self.showRepostToStory
                groupUserDefaults.set(true, forKey: showRepostToStoryMigrationKey)
                SGLogger.shared.log("SGSimpleSettings", "Migrated showRepostToStory. \(self.showRepostToStory) -> \(self.showRepostToStoryV2)")
            }
        } else {
            SGLogger.shared.log("SGSimpleSettings", "Unable to migrate showRepostToStory. Shared UserDefaults suite is not available for '\(APP_GROUP_IDENTIFIER)'.")
        }

        let chatListLinesMigrationKey = "migrated_\(Keys.chatListLines.rawValue)"
        if !UserDefaults.standard.bool(forKey: chatListLinesMigrationKey) {
            let legacyCompactMessagePreviewKey = "compactMessagePreview"
            if UserDefaults.standard.object(forKey: legacyCompactMessagePreviewKey) != nil {
                if UserDefaults.standard.bool(forKey: legacyCompactMessagePreviewKey) {
                    self.chatListLines = ChatListLines.one.rawValue
                }
                UserDefaults.standard.removeObject(forKey: legacyCompactMessagePreviewKey)
                SGLogger.shared.log("SGSimpleSettings", "Migrated compactMessagePreview -> chatListLines. \(self.chatListLines)")
            }
            UserDefaults.standard.set(true, forKey: chatListLinesMigrationKey)
        }

        migrateLegacyDualStores()
    }

    /// Audit D10-02 (dual settings stores): `SGSimpleSettings` keys are now
    /// the single source of truth for folder-tabs, download-manager,
    /// Pro Forward and toast settings. The module stores
    /// (`SGFolderTabSettingsStore`, `SGDownloadQueueController`,
    /// `SGProForwardSettingsStore`) read/write these same
    /// `UserDefaults.standard` keys directly, so a settings row, the
    /// behaviour reader and the backup snapshot can never disagree.
    /// This one-time migration copies any value left under the old
    /// module-local `sg.*` keys into the unified keys and deletes the
    /// old keys, so two live copies never exist. The old keys were never
    /// written by any shipped UI (their `save()` had zero callers), so a
    /// present legacy value can only be hand-set and wins over the
    /// registered default. Raw writes are safe here: this runs from
    /// `init` before `preCacheValues()`, so no typed cache for these
    /// properties has been populated yet.
    private func migrateLegacyDualStores() {
        let defaults = UserDefaults.standard
        let boolMap: [(legacy: String, key: Keys)] = [
            ("sg.folderTabs.showOnBottom", .folderTabsShowOnBottom),
            ("sg.folderTabs.hideTabs", .folderTabsHideTabs),
            ("sg.folderTabs.hideOnScroll", .folderTabsHideOnScroll),
            ("sg.folderTabs.changeOnSwipe", .folderTabsChangeOnSwipe),
            ("sg.folderTabs.infiniteSwipe", .folderTabsInfiniteSwipe),
            ("sg.folderTabs.mergeGroupsAndSupergroups", .folderTabsMergeGroupsAndSupergroups),
            ("sg.proForward.hideNamesDefault", .proForwardHideNamesDefault),
            ("sg.proForward.showDirectForwardButton", .proForwardShowDirectButton),
            ("sg.proForward.confirmDirectForwarding", .proForwardConfirmDirect),
        ]
        for (legacy, key) in boolMap where defaults.object(forKey: legacy) != nil {
            defaults.set(defaults.bool(forKey: legacy), forKey: key.rawValue)
            defaults.removeObject(forKey: legacy)
        }
        let stringMap: [(legacy: String, key: Keys)] = [
            ("sg.folderTabs.style", .folderTabsStyle),
            ("sg.folderTabs.sortOrder", .folderTabsSortOrder),
            ("sg.downloadManager.sortOrder", .downloadSortOrder),
            ("sg.downloadManager.filter", .downloadListFilter),
        ]
        for (legacy, key) in stringMap where defaults.object(forKey: legacy) != nil {
            if let value = defaults.string(forKey: legacy) {
                defaults.set(value, forKey: key.rawValue)
            }
            defaults.removeObject(forKey: legacy)
        }
        if defaults.object(forKey: "sg.folderTabs.tabHeight") != nil {
            defaults.set(defaults.double(forKey: "sg.folderTabs.tabHeight"), forKey: Keys.folderTabsHeight.rawValue)
            defaults.removeObject(forKey: "sg.folderTabs.tabHeight")
        }
        if let legacyOrder = defaults.array(forKey: "sg.folderTabs.customOrder") {
            // Legacy stored [NSNumber] folder ids; the unified key is
            // [String] (backup stringArray). Non-numeric entries drop.
            let order = legacyOrder.compactMap { ($0 as? NSNumber)?.int32Value }.map { String($0) }
            defaults.set(order, forKey: Keys.folderTabsCustomOrder.rawValue)
            defaults.removeObject(forKey: "sg.folderTabs.customOrder")
        }
        if let data = defaults.data(forKey: "sg.toastBanner.json") {
            if let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                if let position = object["position"] as? String {
                    defaults.set(position, forKey: Keys.toastBannerPosition.rawValue)
                }
                if let margin = object["margin"] as? NSNumber {
                    defaults.set(margin.doubleValue, forKey: Keys.toastBannerMargin.rawValue)
                }
                if let type = object["type"] as? String {
                    defaults.set(type, forKey: Keys.toastBannerType.rawValue)
                }
                if let timeout = object["timeoutSeconds"] as? NSNumber {
                    defaults.set(timeout.doubleValue, forKey: Keys.toastBannerTimeoutSeconds.rawValue)
                }
            }
            defaults.removeObject(forKey: "sg.toastBanner.json")
        }
        // Deleted dead keys (D10-14/D10-19): drop any stored values so a
        // restored old backup cannot resurrect them.
        for deadKey in ["toastBannerPaddingHorizontal", "toastBannerPaddingVertical", "toastBannerTextSize", "unreadCountOnlyUnmuted"] {
            defaults.removeObject(forKey: deadKey)
        }
        // Audit D10-03 B3: notifications are permanently off and
        // legacyNotificationsFix must never disable CallKit again (its
        // CallKit term is removed; force the stored value false too, so
        // a restored backup cannot re-arm any other reader).
        defaults.set(false, forKey: Keys.legacyNotificationsFix.rawValue)
        UserDefaults(suiteName: APP_GROUP_IDENTIFIER)?.set(false, forKey: Keys.legacyNotificationsFix.rawValue)
    }
    
    private func preCacheValues() {
        // let dispatchGroup = DispatchGroup()

        let tasks = [
//            { let _ = self.allChatsFolderPositionOverride },
            { let _ = self.tabBarSearchEnabled },
            { let _ = self.allChatsHidden },
            { let _ = self.hideTabBar },
            { let _ = self.bottomTabStyle },
            { let _ = self.compactChatList },
            { let _ = self.chatListLines },
            { let _ = self.compactFolderNames },
            { let _ = self.disableSwipeToRecordStory },
            { let _ = self.rememberLastFolder },
            { let _ = self.quickTranslateButton },
            { let _ = self.stickerSize },
            { let _ = self.stickerTimestamp },
            { let _ = self.hideReactions },
            { let _ = self.disableGalleryCamera },
            { let _ = self.disableSendAsButton },
            { let _ = self.disableSnapDeletionEffect },
            { let _ = self.startTelescopeWithRearCam },
            { let _ = self.hideRecordingButton },
            { let _ = self.inputToolbar },
            { let _ = self.dismissedSGSuggestions },
            { let _ = self.customAppBadge }
        ]

        tasks.forEach { task in
            DispatchQueue.global(qos: .background).async(/*group: dispatchGroup*/) {
                task()
            }
        }

        // dispatchGroup.notify(queue: DispatchQueue.main) {}
    }
    
    public func synchronizeShared() {
        if let groupUserDefaults = UserDefaults(suiteName: APP_GROUP_IDENTIFIER) {
            groupUserDefaults.synchronize()
        }
    }
    
    public enum Keys: String, CaseIterable {
        case hidePhoneInSettings
        case showTabNames
        case startTelescopeWithRearCam
        case accountColorsSaturation
        case uploadSpeedBoost
        case downloadSpeedBoost
        case bottomTabStyle
        case rememberLastFolder
        case lastAccountFolders
        case localDNSForProxyHost
        case sendLargePhotos
        case outgoingPhotoQuality
        case storyStealthMode
        case canUseStealthMode
        case ghostModeEnabled
        case ghostSecretlyRead
        case ghostHideOnlineStatus
        case ghostHideTyping
        case disableSwipeToRecordStory
        case quickTranslateButton
        case outgoingLanguageTranslation
        case hideReactions
        case showRepostToStory
        case showRepostToStoryV2
        case contextShowSelectFromUser
        case contextShowSaveToCloud
        case contextShowRestrict
        // case contextShowBan
        case contextShowHideForwardName
        // MARK: Swiftgram Folder Tabs (W14)
        case folderTabsShowOnBottom
        case folderTabsStyle
        case folderTabsSortOrder
        case folderTabsCustomOrder
        case folderTabsHideTabs
        case folderTabsHideOnScroll
        case folderTabsChangeOnSwipe
        case folderTabsInfiniteSwipe
        case folderTabsMergeGroupsAndSupergroups
        case folderTabsHeight
        // MARK: Swiftgram Download Manager (W14)
        case downloadSortOrder
        case downloadListFilter
        // MARK: Swiftgram Pro Forward + Toast (W15)
        case proForwardHideNamesDefault
        case proForwardShowDirectButton
        case proForwardConfirmDirect
        case toastBannerPosition
        case toastBannerMargin
        // toastBannerPaddingHorizontal/Vertical/TextSize deleted
        // (audit D10-14): the stock UndoOverlayController has no
        // padding/font fields, so those keys could never take effect.
        case toastBannerType
        case toastBannerTimeoutSeconds
        // unreadCountOnlyUnmuted deleted (audit D10-19): zero readers;
        // stock filtered counters already implement count-only-unmuted.
        case contextShowReport
        case contextShowReply
        case contextShowPin
        case contextShowSaveMedia
        case contextShowMessageReplies
        case contextShowJson
        case disableScrollToNextChannel
        case disableScrollToNextTopic
        case disableChatSwipeOptions
        case disableDeleteChatSwipeOption
        case disableGalleryCamera
        case disableGalleryCameraPreview
        case disableSendAsButton
        case disableSnapDeletionEffect
        case stickerSize
        case stickerTimestamp
        case hideRecordingButton
        case hideTabBar
        case showDC
        case showCreationDate
        case showRegDate
        case regDateCache
        case compactChatList
        case chatListLines
        case compactFolderNames
        case allChatsTitleLengthOverride
//        case allChatsFolderPositionOverride
        case allChatsHidden
        case defaultEmojisFirst
        case messageDoubleTapActionOutgoing
        case wideChannelPosts
        case forceEmojiTab
        case forceBuiltInMic
        case secondsInMessages
        case hideChannelBottomButton
        case forceSystemSharing
        case confirmCalls
        case videoPIPSwipeDirection
        case legacyNotificationsFix
        case messageFilterKeywords
        case inputToolbar
        case pinnedMessageNotifications
        case mentionsAndRepliesNotifications
        case primaryUserId
        case status
        case dismissedSGSuggestions
        case duckyAppIconAvailable
        case transcriptionBackend
        case translationBackend
        case translatorLogsExpiration
        case customAppBadge
        case canUseNY
        case nyStyle
        case wideTabBar
        case tabBarSearchEnabled
        case hideStories
        case warnOnStoriesOpen
        case showProfileId
        case sendWithReturnKey
        case videoControlsInFooter
        case combinedMediaViewer
        case hideAccountInNotifications
    }
    
    public enum DownloadSpeedBoostValues: String, CaseIterable {
        case none
        case medium
        case maximum
    }
    
    public enum BottomTabStyleValues: String, CaseIterable {
        case telegram
        case ios
    }
    
    public enum AllChatsTitleLengthOverride: String, CaseIterable {
        case none
        case short
        case long
    }
    
    public enum AllChatsFolderPositionOverride: String, CaseIterable {
        case none
        case last
        case hidden
    }

    public enum ChatListLines: String, CaseIterable {
        case three = "3"
        case two = "2"
        case one = "1"

        public static let defaultValue: ChatListLines = .three
    }
    
    public enum MessageDoubleTapAction: String, CaseIterable {
        case `default`
        case none
        case edit
    }
    
    public enum VideoPIPSwipeDirection: String, CaseIterable {
        case up
        case down
        case none
    }

    public enum TranscriptionBackend: String, CaseIterable {
        case `default`
        case apple
    }

    public enum TranslationBackend: String, CaseIterable {
        case `default`
        case gtranslate
        case system
        // Make sure to update TranslationConfiguration
    }
        
    public enum PinnedMessageNotificationsSettings: String, CaseIterable {
        case `default`
        case silenced
        case disabled
    }
    
    public enum MentionsAndRepliesNotificationsSettings: String, CaseIterable {
        case `default`
        case silenced
        case disabled
    }

    public enum NYStyle: String, CaseIterable {
        case `default`
        case snow
        case lightning
    }
    
    public static let defaultValues: [String: Any] = [
        Keys.hidePhoneInSettings.rawValue: true,
        Keys.showTabNames.rawValue: true,
        Keys.startTelescopeWithRearCam.rawValue: false,
        Keys.accountColorsSaturation.rawValue: 100,
        Keys.uploadSpeedBoost.rawValue: false,
        Keys.downloadSpeedBoost.rawValue: DownloadSpeedBoostValues.none.rawValue,
        Keys.rememberLastFolder.rawValue: false,
        Keys.bottomTabStyle.rawValue: BottomTabStyleValues.telegram.rawValue,
        Keys.lastAccountFolders.rawValue: [:],
        Keys.localDNSForProxyHost.rawValue: false,
        Keys.sendLargePhotos.rawValue: false,
        Keys.outgoingPhotoQuality.rawValue: 70,
        Keys.storyStealthMode.rawValue: false,
        Keys.canUseStealthMode.rawValue: false, // audit 06-F4: align with SGWebSettingsScheme storiesAvailable=false; server fetch grants it
        Keys.ghostModeEnabled.rawValue: false,
        Keys.ghostSecretlyRead.rawValue: false,
        Keys.ghostHideOnlineStatus.rawValue: false,
        Keys.ghostHideTyping.rawValue: false,
        Keys.disableSwipeToRecordStory.rawValue: false,
        Keys.quickTranslateButton.rawValue: false,
        Keys.outgoingLanguageTranslation.rawValue: [:],
        Keys.hideReactions.rawValue: false,
        Keys.showRepostToStory.rawValue: true,
        Keys.contextShowSelectFromUser.rawValue: true,
        Keys.contextShowSaveToCloud.rawValue: true,
        Keys.contextShowRestrict.rawValue: true,
        // Keys.contextShowBan.rawValue: true,
        Keys.contextShowHideForwardName.rawValue: true,
        // MARK: Swiftgram Folder Tabs (W14) — defaults = stock behaviour
        Keys.folderTabsShowOnBottom.rawValue: false,
        Keys.folderTabsStyle.rawValue: "text",
        Keys.folderTabsSortOrder.rawValue: "folderOrder",
        Keys.folderTabsCustomOrder.rawValue: [] as [String],
        Keys.folderTabsHideTabs.rawValue: false,
        Keys.folderTabsHideOnScroll.rawValue: false,
        Keys.folderTabsChangeOnSwipe.rawValue: true,
        Keys.folderTabsInfiniteSwipe.rawValue: false,
        Keys.folderTabsMergeGroupsAndSupergroups.rawValue: false,
        Keys.folderTabsHeight.rawValue: 44.0,
        // MARK: Swiftgram Download Manager (W14)
        Keys.downloadSortOrder.rawValue: "dateDescending",
        Keys.downloadListFilter.rawValue: "all",
        // MARK: Swiftgram Pro Forward + Toast (W15)
        Keys.proForwardHideNamesDefault.rawValue: true,
        Keys.proForwardShowDirectButton.rawValue: true,
        Keys.proForwardConfirmDirect.rawValue: true,
        Keys.toastBannerPosition.rawValue: "bottom",
        Keys.toastBannerMargin.rawValue: 16.0,
        Keys.toastBannerType.rawValue: "info",
        Keys.toastBannerTimeoutSeconds.rawValue: 3.0,
        Keys.contextShowReport.rawValue: true,
        Keys.contextShowReply.rawValue: true,
        Keys.contextShowPin.rawValue: true,
        Keys.contextShowSaveMedia.rawValue: true,
        Keys.contextShowMessageReplies.rawValue: true,
        Keys.contextShowJson.rawValue: false,
        Keys.disableScrollToNextChannel.rawValue: false,
        Keys.disableScrollToNextTopic.rawValue: false,
        Keys.disableChatSwipeOptions.rawValue: false,
        Keys.disableDeleteChatSwipeOption.rawValue: false,
        Keys.disableGalleryCamera.rawValue: false,
        Keys.disableGalleryCameraPreview.rawValue: false,
        Keys.disableSendAsButton.rawValue: false,
        Keys.disableSnapDeletionEffect.rawValue: false,
        Keys.stickerSize.rawValue: 100,
        Keys.stickerTimestamp.rawValue: true,
        Keys.hideRecordingButton.rawValue: false,
        Keys.hideTabBar.rawValue: false,
        Keys.showDC.rawValue: false,
        Keys.showCreationDate.rawValue: true,
        Keys.showRegDate.rawValue: true,
        Keys.regDateCache.rawValue: [:],
        Keys.compactChatList.rawValue: false,
        Keys.chatListLines.rawValue: ChatListLines.defaultValue.rawValue,
        Keys.compactFolderNames.rawValue: false,
        Keys.allChatsTitleLengthOverride.rawValue: AllChatsTitleLengthOverride.none.rawValue,
//        Keys.allChatsFolderPositionOverride.rawValue: AllChatsFolderPositionOverride.none.rawValue
        Keys.allChatsHidden.rawValue: false,
        Keys.defaultEmojisFirst.rawValue: false,
        Keys.messageDoubleTapActionOutgoing.rawValue: MessageDoubleTapAction.default.rawValue,
        Keys.wideChannelPosts.rawValue: false,
        Keys.forceEmojiTab.rawValue: false,
        Keys.forceBuiltInMic.rawValue: false,
        Keys.hideChannelBottomButton.rawValue: false,
        Keys.secondsInMessages.rawValue: false,
        Keys.forceSystemSharing.rawValue: false,
        Keys.confirmCalls.rawValue: true,
        Keys.videoPIPSwipeDirection.rawValue: VideoPIPSwipeDirection.up.rawValue,
        Keys.messageFilterKeywords.rawValue: [],
        Keys.inputToolbar.rawValue: false,
        Keys.primaryUserId.rawValue: "",
        Keys.dismissedSGSuggestions.rawValue: [],
        Keys.duckyAppIconAvailable.rawValue: true,
        Keys.transcriptionBackend.rawValue: TranscriptionBackend.default.rawValue,
        Keys.translationBackend.rawValue: TranslationBackend.default.rawValue,
        Keys.translatorLogsExpiration.rawValue: 0.0,
        Keys.customAppBadge.rawValue: "",
        Keys.canUseNY.rawValue: false,
        Keys.nyStyle.rawValue: NYStyle.default.rawValue,
        Keys.wideTabBar.rawValue: false,
        Keys.tabBarSearchEnabled.rawValue: true,
        Keys.hideStories.rawValue: false,
        Keys.warnOnStoriesOpen.rawValue: false,
        Keys.showProfileId.rawValue: true,
        Keys.sendWithReturnKey.rawValue: false,
        Keys.videoControlsInFooter.rawValue: false,
        Keys.combinedMediaViewer.rawValue: false,
    ]
    
    public static let groupDefaultValues: [String: Any] = [
        Keys.legacyNotificationsFix.rawValue: false,
        Keys.pinnedMessageNotifications.rawValue: PinnedMessageNotificationsSettings.default.rawValue,
        Keys.mentionsAndRepliesNotifications.rawValue: MentionsAndRepliesNotificationsSettings.default.rawValue,
        Keys.status.rawValue: 1,
        Keys.showRepostToStoryV2.rawValue: true,
        Keys.hideAccountInNotifications.rawValue: false,
    ]
    
    @UserDefault(key: Keys.hidePhoneInSettings.rawValue)
    public var hidePhoneInSettings: Bool
    
    @UserDefault(key: Keys.showTabNames.rawValue)
    public var showTabNames: Bool
    
    @UserDefault(key: Keys.startTelescopeWithRearCam.rawValue)
    public var startTelescopeWithRearCam: Bool
    
    @UserDefault(key: Keys.accountColorsSaturation.rawValue)
    public var accountColorsSaturation: Int32
    
    @UserDefault(key: Keys.uploadSpeedBoost.rawValue)
    public var uploadSpeedBoost: Bool
    
    @UserDefault(key: Keys.downloadSpeedBoost.rawValue)
    public var downloadSpeedBoost: String
    
    @UserDefault(key: Keys.rememberLastFolder.rawValue)
    public var rememberLastFolder: Bool
    
    // Disabled while Telegram is migrating to Glass
    // @UserDefault(key: Keys.bottomTabStyle.rawValue)
    public var bottomTabStyle: String {
        set {}
        get {
            return BottomTabStyleValues.ios.rawValue
        }
    }
    
    public var lastAccountFolders = UserDefaultsBackedDictionary<String, Int32>(userDefaultsKey: Keys.lastAccountFolders.rawValue, threadSafe: false)
    
    @UserDefault(key: Keys.localDNSForProxyHost.rawValue)
    public var localDNSForProxyHost: Bool
    
    @UserDefault(key: Keys.sendLargePhotos.rawValue)
    public var sendLargePhotos: Bool {
        didSet { UserDefaults(suiteName: APP_GROUP_IDENTIFIER)?.set(self.sendLargePhotos, forKey: Keys.sendLargePhotos.rawValue) }
    }
    
    @UserDefault(key: Keys.outgoingPhotoQuality.rawValue)
    public var outgoingPhotoQuality: Int32 {
        didSet { UserDefaults(suiteName: APP_GROUP_IDENTIFIER)?.set(self.outgoingPhotoQuality, forKey: Keys.outgoingPhotoQuality.rawValue) }
    }

    // Read fresh values across processes; extension-local defaults do not contain the app's preferences.
    public var sharePhotoSettings: (sendLargePhotos: Bool, quality: Double) {
        let defaults = UserDefaults(suiteName: APP_GROUP_IDENTIFIER)
        let large = defaults?.object(forKey: Keys.sendLargePhotos.rawValue) as? Bool ?? false
        let quality = defaults?.object(forKey: Keys.outgoingPhotoQuality.rawValue) as? NSNumber
        return (large, Double(min(100, max(0, quality?.intValue ?? 70))) / 100.0)
    }

    @UserDefault(key: Keys.hideStories.rawValue)
    public var hideStories: Bool

    @UserDefault(key: Keys.warnOnStoriesOpen.rawValue)
    public var warnOnStoriesOpen: Bool
    
    @UserDefault(key: Keys.storyStealthMode.rawValue)
    public var storyStealthMode: Bool
    
    @UserDefault(key: Keys.canUseStealthMode.rawValue)
    public var canUseStealthMode: Bool

    // Ghost Mode (Android TurboTel/KRGram port, G1–G4). Global, not per-account.
    // Stored in the app-group suite (G-A, following the hideAccountInNotifications
    // precedent) so extension processes — Siri intents, notification service —
    // see the same flags: GhostReadGate OR-reads both stores, and the gating
    // code in those processes must not read `false` for a flag the user turned
    // on in the app. A one-time migration in migrate() copies any standard
    // values to the group suite and then removes the standard keys (a stale
    // standard `true` would otherwise pin the gate closed forever). The three
    // sub-toggles keep their stored value while the master switch is off, so
    // re-enabling Ghost Mode restores the previous sub-choices; gating code
    // must read the effective values below (master && sub), not the raw
    // sub-toggles.
    @UserDefault(key: Keys.ghostModeEnabled.rawValue, userDefaults: sgAppGroupUserDefaults())
    public var ghostModeEnabled: Bool

    @UserDefault(key: Keys.ghostSecretlyRead.rawValue, userDefaults: sgAppGroupUserDefaults())
    public var ghostSecretlyRead: Bool

    @UserDefault(key: Keys.ghostHideOnlineStatus.rawValue, userDefaults: sgAppGroupUserDefaults())
    public var ghostHideOnlineStatus: Bool

    @UserDefault(key: Keys.ghostHideTyping.rawValue, userDefaults: sgAppGroupUserDefaults())
    public var ghostHideTyping: Bool
    
    @UserDefault(key: Keys.disableSwipeToRecordStory.rawValue)
    public var disableSwipeToRecordStory: Bool   
    
    @UserDefault(key: Keys.quickTranslateButton.rawValue)
    public var quickTranslateButton: Bool
    
    public var outgoingLanguageTranslation = UserDefaultsBackedDictionary<String, String>(userDefaultsKey: Keys.outgoingLanguageTranslation.rawValue, threadSafe: false)
    
    @UserDefault(key: Keys.hideReactions.rawValue)
    public var hideReactions: Bool

    // @available(*, deprecated, message: "Use showRepostToStoryV2 instead")
    @UserDefault(key: Keys.showRepostToStory.rawValue)
    public var showRepostToStory: Bool

    @UserDefault(key: Keys.showRepostToStoryV2.rawValue, userDefaults: UserDefaults(suiteName: APP_GROUP_IDENTIFIER) ?? .standard)
    public var showRepostToStoryV2: Bool

    @UserDefault(key: Keys.contextShowRestrict.rawValue)
    public var contextShowRestrict: Bool

    /*@UserDefault(key: Keys.contextShowBan.rawValue)
    public var contextShowBan: Bool*/

    @UserDefault(key: Keys.contextShowSelectFromUser.rawValue)
    public var contextShowSelectFromUser: Bool

    @UserDefault(key: Keys.contextShowSaveToCloud.rawValue)
    public var contextShowSaveToCloud: Bool

    @UserDefault(key: Keys.contextShowHideForwardName.rawValue)
    public var contextShowHideForwardName: Bool

    // MARK: Swiftgram Folder Tabs (W14)
    @UserDefault(key: Keys.folderTabsShowOnBottom.rawValue)
    public var folderTabsShowOnBottom: Bool
    @UserDefault(key: Keys.folderTabsStyle.rawValue)
    public var folderTabsStyle: String
    @UserDefault(key: Keys.folderTabsSortOrder.rawValue)
    public var folderTabsSortOrder: String
    @UserDefault(key: Keys.folderTabsCustomOrder.rawValue)
    public var folderTabsCustomOrder: [String]
    @UserDefault(key: Keys.folderTabsHideTabs.rawValue)
    public var folderTabsHideTabs: Bool
    @UserDefault(key: Keys.folderTabsHideOnScroll.rawValue)
    public var folderTabsHideOnScroll: Bool
    @UserDefault(key: Keys.folderTabsChangeOnSwipe.rawValue)
    public var folderTabsChangeOnSwipe: Bool
    @UserDefault(key: Keys.folderTabsInfiniteSwipe.rawValue)
    public var folderTabsInfiniteSwipe: Bool
    @UserDefault(key: Keys.folderTabsMergeGroupsAndSupergroups.rawValue)
    public var folderTabsMergeGroupsAndSupergroups: Bool
    @UserDefault(key: Keys.folderTabsHeight.rawValue)
    public var folderTabsHeight: Double
    // MARK: Swiftgram Download Manager (W14)
    @UserDefault(key: Keys.downloadSortOrder.rawValue)
    public var downloadSortOrder: String
    @UserDefault(key: Keys.downloadListFilter.rawValue)
    public var downloadListFilter: String
    // MARK: Swiftgram Pro Forward + Toast (W15)
    @UserDefault(key: Keys.proForwardHideNamesDefault.rawValue)
    public var proForwardHideNamesDefault: Bool
    @UserDefault(key: Keys.proForwardShowDirectButton.rawValue)
    public var proForwardShowDirectButton: Bool
    @UserDefault(key: Keys.proForwardConfirmDirect.rawValue)
    public var proForwardConfirmDirect: Bool
    @UserDefault(key: Keys.toastBannerPosition.rawValue)
    public var toastBannerPosition: String
    @UserDefault(key: Keys.toastBannerMargin.rawValue)
    public var toastBannerMargin: Double
    @UserDefault(key: Keys.toastBannerType.rawValue)
    public var toastBannerType: String
    @UserDefault(key: Keys.toastBannerTimeoutSeconds.rawValue)
    public var toastBannerTimeoutSeconds: Double

    @UserDefault(key: Keys.contextShowReport.rawValue)
    public var contextShowReport: Bool

    @UserDefault(key: Keys.contextShowReply.rawValue)
    public var contextShowReply: Bool

    @UserDefault(key: Keys.contextShowPin.rawValue)
    public var contextShowPin: Bool

    @UserDefault(key: Keys.contextShowSaveMedia.rawValue)
    public var contextShowSaveMedia: Bool

    @UserDefault(key: Keys.contextShowMessageReplies.rawValue)
    public var contextShowMessageReplies: Bool
    
    @UserDefault(key: Keys.contextShowJson.rawValue)
    public var contextShowJson: Bool
    
    @UserDefault(key: Keys.disableScrollToNextChannel.rawValue)
    public var disableScrollToNextChannel: Bool

    @UserDefault(key: Keys.disableScrollToNextTopic.rawValue)
    public var disableScrollToNextTopic: Bool

    @UserDefault(key: Keys.disableChatSwipeOptions.rawValue)
    public var disableChatSwipeOptions: Bool

    @UserDefault(key: Keys.disableDeleteChatSwipeOption.rawValue)
    public var disableDeleteChatSwipeOption: Bool

    @UserDefault(key: Keys.disableGalleryCamera.rawValue)
    public var disableGalleryCamera: Bool

    @UserDefault(key: Keys.disableGalleryCameraPreview.rawValue)
    public var disableGalleryCameraPreview: Bool

    @UserDefault(key: Keys.disableSendAsButton.rawValue)
    public var disableSendAsButton: Bool

    @UserDefault(key: Keys.disableSnapDeletionEffect.rawValue)
    public var disableSnapDeletionEffect: Bool
    
    @UserDefault(key: Keys.stickerSize.rawValue)
    public var stickerSize: Int32
    
    @UserDefault(key: Keys.stickerTimestamp.rawValue)
    public var stickerTimestamp: Bool    

    @UserDefault(key: Keys.hideRecordingButton.rawValue)
    public var hideRecordingButton: Bool
    
    @UserDefault(key: Keys.hideTabBar.rawValue)
    public var hideTabBar: Bool

    @UserDefault(key: Keys.showProfileId.rawValue)
    public var showProfileId: Bool
    
    @UserDefault(key: Keys.showDC.rawValue)
    public var showDC: Bool
    
    @UserDefault(key: Keys.showCreationDate.rawValue)
    public var showCreationDate: Bool

    @UserDefault(key: Keys.showRegDate.rawValue)
    public var showRegDate: Bool

    public var regDateCache = UserDefaultsBackedDictionary<String, Data>(userDefaultsKey: Keys.regDateCache.rawValue, threadSafe: false)
    
    @UserDefault(key: Keys.compactChatList.rawValue)
    public var compactChatList: Bool

    @UserDefault(key: Keys.chatListLines.rawValue)
    public var chatListLines: String

    @UserDefault(key: Keys.compactFolderNames.rawValue)
    public var compactFolderNames: Bool
    
    @UserDefault(key: Keys.allChatsTitleLengthOverride.rawValue)
    public var allChatsTitleLengthOverride: String
//    
//    @UserDefault(key: Keys.allChatsFolderPositionOverride.rawValue)
//    public var allChatsFolderPositionOverride: String
    @UserDefault(key: Keys.allChatsHidden.rawValue)
    public var allChatsHidden: Bool

    @UserDefault(key: Keys.defaultEmojisFirst.rawValue)
    public var defaultEmojisFirst: Bool
    
    @UserDefault(key: Keys.messageDoubleTapActionOutgoing.rawValue)
    public var messageDoubleTapActionOutgoing: String
    
    @UserDefault(key: Keys.wideChannelPosts.rawValue)
    public var wideChannelPosts: Bool

    @UserDefault(key: Keys.forceEmojiTab.rawValue)
    public var forceEmojiTab: Bool
    
    @UserDefault(key: Keys.forceBuiltInMic.rawValue)
    public var forceBuiltInMic: Bool
    
    @UserDefault(key: Keys.secondsInMessages.rawValue)
    public var secondsInMessages: Bool
    
    @UserDefault(key: Keys.hideChannelBottomButton.rawValue)
    public var hideChannelBottomButton: Bool

    @UserDefault(key: Keys.forceSystemSharing.rawValue)
    public var forceSystemSharing: Bool

    @UserDefault(key: Keys.confirmCalls.rawValue)
    public var confirmCalls: Bool
    
    @UserDefault(key: Keys.videoPIPSwipeDirection.rawValue)
    public var videoPIPSwipeDirection: String

    @UserDefault(key: Keys.legacyNotificationsFix.rawValue, userDefaults: UserDefaults(suiteName: APP_GROUP_IDENTIFIER) ?? .standard)
    public var legacyNotificationsFix: Bool
    
    @UserDefault(key: Keys.status.rawValue, userDefaults: UserDefaults(suiteName: APP_GROUP_IDENTIFIER) ?? .standard)
    public var status: Int64

    public var ephemeralStatus: Int64 = 1
    
    @UserDefault(key: Keys.messageFilterKeywords.rawValue)
    public var messageFilterKeywords: [String]
    
    @UserDefault(key: Keys.inputToolbar.rawValue)
    public var inputToolbar: Bool

    @UserDefault(key: Keys.sendWithReturnKey.rawValue)
    public var sendWithReturnKey: Bool
    
    @UserDefault(key: Keys.pinnedMessageNotifications.rawValue, userDefaults: UserDefaults(suiteName: APP_GROUP_IDENTIFIER) ?? .standard)
    public var pinnedMessageNotifications: String
    
    @UserDefault(key: Keys.mentionsAndRepliesNotifications.rawValue, userDefaults: UserDefaults(suiteName: APP_GROUP_IDENTIFIER) ?? .standard)
    public var mentionsAndRepliesNotifications: String
    
    @UserDefault(key: Keys.primaryUserId.rawValue)
    public var primaryUserId: String

    @UserDefault(key: Keys.dismissedSGSuggestions.rawValue)
    public var dismissedSGSuggestions: [String]

    @UserDefault(key: Keys.duckyAppIconAvailable.rawValue)
    public var duckyAppIconAvailable: Bool

    @UserDefault(key: Keys.transcriptionBackend.rawValue)
    public var transcriptionBackend: String

    @UserDefault(key: Keys.translationBackend.rawValue)
    public var translationBackend: String

    @UserDefault(key: Keys.translatorLogsExpiration.rawValue)
    private var translatorLogsExpiration: Double

    public var translatorLogsEnabled: Bool {
        if self.translatorLogsExpiration > Date().timeIntervalSince1970 {
            return true
        }
        if self.translatorLogsExpiration != 0.0 {
            self.translatorLogsExpiration = 0.0
        }
        return false
    }

    public func setTranslatorLogsEnabled(_ enabled: Bool) {
        self.translatorLogsExpiration = enabled ? Date().addingTimeInterval(24.0 * 60.0 * 60.0).timeIntervalSince1970 : 0.0
    }

    @UserDefault(key: Keys.customAppBadge.rawValue)
    public var customAppBadge: String

    @UserDefault(key: Keys.canUseNY.rawValue)
    public var canUseNY: Bool

    @UserDefault(key: Keys.nyStyle.rawValue)
    public var nyStyle: String

    @UserDefault(key: Keys.wideTabBar.rawValue)
    public var wideTabBar: Bool
    
    @UserDefault(key: Keys.tabBarSearchEnabled.rawValue)
    public var tabBarSearchEnabled: Bool

    @UserDefault(key: Keys.videoControlsInFooter.rawValue)
    public var videoControlsInFooter: Bool

    @UserDefault(key: Keys.combinedMediaViewer.rawValue)
    public var combinedMediaViewer: Bool

    @UserDefault(key: Keys.hideAccountInNotifications.rawValue, userDefaults: UserDefaults(suiteName: APP_GROUP_IDENTIFIER) ?? .standard)
    public var hideAccountInNotifications: Bool
}

extension SGSimpleSettings {
    public var isStealthModeEnabled: Bool {
        return storyStealthMode && canUseStealthMode
    }

    /// Effective Ghost Mode state for gating code (Workers 4–6): a sub-feature
    /// is only in effect while the master switch is on. Read these, not the
    /// raw sub-toggle properties, when deciding whether to suppress a
    /// read receipt / online ping / typing action.
    public var isGhostSecretlyReadActive: Bool {
        return ghostModeEnabled && ghostSecretlyRead
    }

    public var isGhostHideOnlineStatusActive: Bool {
        return ghostModeEnabled && ghostHideOnlineStatus
    }

    public var isGhostHideTypingActive: Bool {
        return ghostModeEnabled && ghostHideTyping
    }
    
    public static func makeOutgoingLanguageTranslationKey(accountId: Int64, peerId: Int64) -> String {
        return "\(accountId):\(peerId)"
    }
}

extension SGSimpleSettings {
    public var translationBackendEnum: SGSimpleSettings.TranslationBackend {
        return TranslationBackend(rawValue: translationBackend) ?? .default
    }
    
    public var transcriptionBackendEnum: SGSimpleSettings.TranscriptionBackend {
        return TranscriptionBackend(rawValue: transcriptionBackend) ?? .default
    }
}

extension SGSimpleSettings {
    public var isNYEnabled: Bool {
        return canUseNY && NYStyle(rawValue: nyStyle) != .default
    }
}

public func getSGDownloadPartSize(_ default: Int64, fileSize: Int64?) -> Int64 {
    let currentDownloadSetting = SGSimpleSettings.shared.downloadSpeedBoost
    // Increasing chunk size for small files make it worse in terms of overall download performance
    let smallFileSizeThreshold = 1 * 1024 * 1024 // 1 MB
    switch (currentDownloadSetting) {
        case SGSimpleSettings.DownloadSpeedBoostValues.medium.rawValue:
            if let fileSize, fileSize <= smallFileSizeThreshold {
                return `default`
            }
            return 512 * 1024
        case SGSimpleSettings.DownloadSpeedBoostValues.maximum.rawValue:
            if let fileSize, fileSize <= smallFileSizeThreshold {
                return `default`
            }
            return 1024 * 1024
        default:
            return `default`
    }
}

public func getSGMaxPendingParts(_ default: Int) -> Int {
    let currentDownloadSetting = SGSimpleSettings.shared.downloadSpeedBoost
    switch (currentDownloadSetting) {
        case SGSimpleSettings.DownloadSpeedBoostValues.medium.rawValue:
            return 8
        case SGSimpleSettings.DownloadSpeedBoostValues.maximum.rawValue:
            return 12
        default:
            return `default`
    }
}

public func sgUseShortAllChatsTitle(_ default: Bool) -> Bool {
    let currentOverride = SGSimpleSettings.shared.allChatsTitleLengthOverride
    switch (currentOverride) {
        case SGSimpleSettings.AllChatsTitleLengthOverride.short.rawValue:
            return true
        case SGSimpleSettings.AllChatsTitleLengthOverride.long.rawValue:
            return false
        default:
            return `default`
    }
}
