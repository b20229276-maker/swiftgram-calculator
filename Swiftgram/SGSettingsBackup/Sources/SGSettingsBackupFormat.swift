import Foundation
import SGFavoriteMessages

/// Versioned, local-only JSON backup format for the mod's settings.
///
/// Android counterpart: TurboTel `TurboSaveSetting` / `TurboRestoreSetting` /
/// `TurboResetSetting` and KRGram's reset/restore/save-settings rows
/// (ARSC `0x7f102b27-2d`, inventory §3.4 settings hub, §3.5 K1). Android wrote
/// its settings to a local folder (`TurboBackupFiles`); the iOS equivalent is
/// a single JSON file the user saves / opens through the share sheet and the
/// system file picker. There is no iCloud, no server and no remote config
/// anywhere in this module (inventory §3.5 K6/K7: do NOT port).
///
/// Example document (abridged):
/// ```json
/// {
///   "format": "swiftgram-settings-backup",
///   "formatVersion": 1,
///   "app": "swiftgram-ios",
///   "exportedAt": 1796000000,
///   "exportedFromVersion": "13.2.1",
///   "settings": { "hideStories": true, "stickerSize": 100 },
///   "ghost": { "ghostModeEnabled": true, "ghostSecretlyRead": true,
///              "ghostHideOnlineStatus": true, "ghostHideTyping": false },
///   "favoriteMessages": {
///     "sgFavoriteMessagesBackupVersion": 1, "accountId": 123,
///     "categories": [{ "id": "…", "name": "Work", "createdAt": 1796000000, "sortOrder": 0 }],
///     "tags": [{ "peerId": 123, "messageId": 42, "categoryIds": ["…"] }],
///     "isEnabled": true
///   },
///   "dialogCategories": [
///     { "id": "…", "title": "Family", "peerIds": [123, 456] }
///   ]
/// }
/// ```
///
/// Dates are unix seconds (`.secondsSince1970`), matching Worker 13's
/// `FavoriteMessagesStore` — the one date-carrying section
/// (`favoriteMessages.categories[].createdAt`) must encode exactly as
/// Worker 13's own files do.
///
/// What is deliberately NOT in the file (see README.md for the full list):
/// hidden-chat IDs (`sgHiddenChats.<accountId>`), hidden-account IDs
/// (`sgHiddenAccountIds`), passcodes / pattern hashes (Keychain) and lock
/// state are NEVER exported. A restore can therefore never unhide anything,
/// and a backup file handed to someone else leaks no hidden-chat membership.
public struct SGSettingsBackupDocument: Codable, Equatable {
    /// Bump this when the schema changes in a backwards-incompatible way.
    /// Import rejects any other value with
    /// `SGSettingsBackupError.unsupportedFormatVersion` — never silently
    /// misreads a newer/older file.
    public static let currentFormatVersion = 1
    /// Magic string identifying the file kind. Import rejects a file whose
    /// `format` differs, so a random JSON file can never be mistaken for a
    /// settings backup.
    public static let formatIdentifier = "swiftgram-settings-backup"
    public static let appIdentifier = "swiftgram-ios"

    public var format: String
    public var formatVersion: Int
    public var app: String
    public var exportedAt: Date
    public var exportedFromVersion: String?
    /// Mod settings, keyed by `SGSimpleSettings.Keys` raw value. Only keys
    /// listed in `SGSettingsBackupSnapshot.entries` are written or applied;
    /// anything else in an imported file is ignored and counted
    /// (forward compatibility with settings added by later versions).
    public var settings: [String: SGBackupValue]
    /// Ghost-mode flags. Always present on export: the typed
    /// `SGSimpleSettings` ghost properties have registered `false`
    /// defaults, so an untouched install exports four `false`s (see
    /// `SGSettingsBackupSnapshot.snapshotGhostFlags`). `nil` only when
    /// the section is absent from an imported file, in which case the
    /// stored flags are left alone. (R4 fix: the earlier doc said the
    /// section was omitted when no flag was stored — that contradicted
    /// the snapshot code; the code was right.)
    public var ghost: SGSettingsBackupGhostFlags?
    /// Favourite-message categories + tags, in Worker 13's own backup
    /// shape (`FavoriteMessagesBackupSchema.Backup`). `nil` when no
    /// provider is registered (Worker 13's store not linked yet) — see
    /// `SGFavoriteMessageCategoriesProvider` and
    /// `SGFavoriteMessagesBackupAdapter`.
    public var favoriteMessages: FavoriteMessagesBackupSchema.Backup?
    /// Dialog (tab/folder) categories. `nil` = the section is absent
    /// from the file (import leaves the stored categories alone);
    /// `[]` = explicitly empty (import replaces with an empty list,
    /// i.e. wipes them). Export always writes the section (possibly
    /// `[]`). (R4 fix: was non-optional, so a file omitting the key
    /// decoded to `[]` and a restore silently wiped categories.)
    public var dialogCategories: [SGDialogCategory]?

    public init(
        format: String = SGSettingsBackupDocument.formatIdentifier,
        formatVersion: Int = SGSettingsBackupDocument.currentFormatVersion,
        app: String = SGSettingsBackupDocument.appIdentifier,
        exportedAt: Date = Date(),
        exportedFromVersion: String? = nil,
        settings: [String: SGBackupValue] = [:],
        ghost: SGSettingsBackupGhostFlags? = nil,
        favoriteMessages: FavoriteMessagesBackupSchema.Backup? = nil,
        dialogCategories: [SGDialogCategory]? = nil
    ) {
        self.format = format
        self.formatVersion = formatVersion
        self.app = app
        self.exportedAt = exportedAt
        self.exportedFromVersion = exportedFromVersion
        self.settings = settings
        self.ghost = ghost
        self.favoriteMessages = favoriteMessages
        self.dialogCategories = dialogCategories
    }
}

/// One settings value. A closed enum (instead of `Any`) so encode/decode is
/// total: a value of an unexpected JSON type is a decode error for that key,
/// never a crash, and import skips that key and records a warning.
public enum SGBackupValue: Codable, Equatable {
    case bool(Bool)
    case integer(Int64)
    case double(Double)
    case string(String)
    case stringArray([String])
    case stringIntegerDictionary([String: Int64])
    case stringStringDictionary([String: String])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int64.self) {
            self = .integer(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([String].self) {
            self = .stringArray(value)
        } else if let value = try? container.decode([String: Int64].self) {
            self = .stringIntegerDictionary(value)
        } else if let value = try? container.decode([String: String].self) {
            self = .stringStringDictionary(value)
        } else {
            throw DecodingError.typeMismatch(
                SGBackupValue.self,
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Unsupported settings value type; expected Bool, number, String, [String] or [String: primitive] dictionary."
                )
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .bool(value):
            try container.encode(value)
        case let .integer(value):
            try container.encode(value)
        case let .double(value):
            try container.encode(value)
        case let .string(value):
            try container.encode(value)
        case let .stringArray(value):
            try container.encode(value)
        case let .stringIntegerDictionary(value):
            try container.encode(value)
        case let .stringStringDictionary(value):
            try container.encode(value)
        }
    }
}

/// Ghost-mode flags (inventory §3.1 G1–G4), mirroring the typed
/// `SGSimpleSettings` properties landed by the ghost worker
/// (`ghostModeEnabled`, `ghostSecretlyRead`, `ghostHideOnlineStatus`,
/// `ghostHideTyping` — app-group `UserDefaults` suite since G-A, global
/// not per-account).
/// The four stored values are backed up independently of each other: the
/// sub-toggles keep their stored value while the master switch is off, so
/// re-enabling Ghost Mode restores the previous sub-choices, and the
/// backup must preserve exactly that. Gating code reads the effective
/// values (`isGhostSecretlyReadActive` etc., master && sub), not these
/// raw flags — but the backup stores the raw flags, so a restore
/// reproduces the same effective state.
public struct SGSettingsBackupGhostFlags: Codable, Equatable {
    /// Master switch (`GhostMode`).
    public var ghostModeEnabled: Bool
    /// Secretly read messages (`GhostHideReading`, G2).
    public var ghostSecretlyRead: Bool
    /// Hide online status (`GhostHideStatus`, G3).
    public var ghostHideOnlineStatus: Bool
    /// Hide typing (`GhostHideTyping`, G4).
    public var ghostHideTyping: Bool

    public init(ghostModeEnabled: Bool = false, ghostSecretlyRead: Bool = false, ghostHideOnlineStatus: Bool = false, ghostHideTyping: Bool = false) {
        self.ghostModeEnabled = ghostModeEnabled
        self.ghostSecretlyRead = ghostSecretlyRead
        self.ghostHideOnlineStatus = ghostHideOnlineStatus
        self.ghostHideTyping = ghostHideTyping
    }
}

/// One dialog (tab/folder) category (Android: `TurboDialogCategories`,
/// `TurboNewCategory`, inventory §3.4).
///
/// No iOS dialog-category store exists yet. The contract until one lands:
/// categories are kept as JSON `Data` in `UserDefaults.standard` under
/// `SGDialogCategory.userDefaultsKey`, encoded as `[SGDialogCategory]`.
/// The categories worker must adopt that key (or update
/// `SGSettingsBackupSnapshot` to read its store) — the backup field names
/// stay the same either way, so v1 files stay valid. Stock Telegram folders
/// are server-side and are NOT part of this backup; only the mod's custom
/// categories are.
public struct SGDialogCategory: Codable, Equatable {
    /// Stable category id (UUID string).
    public var id: String
    public var title: String
    /// Peer ids in this category, in display order.
    public var peerIds: [Int64]
    public var sortOrder: Int?

    public static let userDefaultsKey = "sgDialogCategories"

    public init(id: String, title: String, peerIds: [Int64] = [], sortOrder: Int? = nil) {
        self.id = id
        self.title = title
        self.peerIds = peerIds
        self.sortOrder = sortOrder
    }
}

/// What import did, per section — shown to the user and logged, so a
/// partial restore is never mistaken for a full one.
public struct SGSettingsBackupApplyResult: Equatable {
    public var settingsApplied: Int
    public var settingsSkippedUnknownKey: Int
    public var settingsSkippedWrongType: Int
    public var settingsSkippedReadOnly: Int
    public var ghostApplied: Bool
    public var favoriteMessageCategoriesApplied: Int
    public var favoriteMessageTagsApplied: Int
    public var favoriteMessageCategoriesSkipped: Int
    public var dialogCategoriesApplied: Int
    public var dialogCategoriesSkipped: Int
    /// Sections that were validated but deliberately not applied, with the
    /// reason (e.g. favourite categories with no Worker 13 provider yet).
    public var skippedSections: [String]
    /// Non-fatal warnings collected during validation (dropped categories,
    /// out-of-range values, …). The import still succeeds.
    public var warnings: [String]
    /// The restored settings only take effect after a restart: the live
    /// `SGSimpleSettings` accessors cache their values and have no
    /// invalidation API, and most of these toggles already require a restart
    /// in `SGSettingsController` (`askForRestart`). Always true.
    public var restartRequired: Bool

    public init(
        settingsApplied: Int = 0,
        settingsSkippedUnknownKey: Int = 0,
        settingsSkippedWrongType: Int = 0,
        settingsSkippedReadOnly: Int = 0,
        ghostApplied: Bool = false,
        favoriteMessageCategoriesApplied: Int = 0,
        favoriteMessageTagsApplied: Int = 0,
        favoriteMessageCategoriesSkipped: Int = 0,
        dialogCategoriesApplied: Int = 0,
        dialogCategoriesSkipped: Int = 0,
        skippedSections: [String] = [],
        warnings: [String] = [],
        restartRequired: Bool = true
    ) {
        self.settingsApplied = settingsApplied
        self.settingsSkippedUnknownKey = settingsSkippedUnknownKey
        self.settingsSkippedWrongType = settingsSkippedWrongType
        self.settingsSkippedReadOnly = settingsSkippedReadOnly
        self.ghostApplied = ghostApplied
        self.favoriteMessageCategoriesApplied = favoriteMessageCategoriesApplied
        self.favoriteMessageTagsApplied = favoriteMessageTagsApplied
        self.favoriteMessageCategoriesSkipped = favoriteMessageCategoriesSkipped
        self.dialogCategoriesApplied = dialogCategoriesApplied
        self.dialogCategoriesSkipped = dialogCategoriesSkipped
        self.skippedSections = skippedSections
        self.warnings = warnings
        self.restartRequired = restartRequired
    }
}

public enum SGSettingsBackupError: Error, LocalizedError {
    case emptyFile
    case fileTooLarge(size: Int, limit: Int)
    case invalidJSON(underlying: Error)
    case unsupportedFormatVersion(found: Int?)
    case wrongFormatIdentifier(found: String?)
    case wrongAppIdentifier(found: String?)
    case unreadableFile(underlying: Error)
    case writeFailed(underlying: Error)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .emptyFile:
            return "The file is empty."
        case let .fileTooLarge(size, limit):
            return "The file is too large (\(size) bytes; limit \(limit) bytes)."
        case let .invalidJSON(underlying):
            return "The file is not a valid settings backup: \(underlying.localizedDescription)"
        case let .unsupportedFormatVersion(found):
            if let found {
                return "Unsupported backup format version \(found). This build reads version \(SGSettingsBackupDocument.currentFormatVersion)."
            } else {
                return "The file has no format version and cannot be restored."
            }
        case let .wrongFormatIdentifier(found):
            return "This file is not a Swiftgram settings backup (\(found ?? "missing format"))."
        case let .wrongAppIdentifier(found):
            return "This backup is from a different app (\(found ?? "unknown")) and cannot be restored here."
        case let .unreadableFile(underlying):
            return "Could not read the file: \(underlying.localizedDescription)"
        case let .writeFailed(underlying):
            return "Could not write the backup file: \(underlying.localizedDescription)"
        case .cancelled:
            return "Cancelled."
        }
    }
}
