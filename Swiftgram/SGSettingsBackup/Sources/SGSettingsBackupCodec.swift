import Foundation
import SGFavoriteMessages
import SGLogging

/// Encode / decode / validate the backup document.
///
/// Decoding is deliberately strict about the envelope (`format`,
/// `formatVersion`, `app`) and lenient about the contents: unknown settings
/// keys are ignored, a wrongly-typed value for a known key is skipped, and
/// an invalid category is dropped with a warning. A bad file is therefore
/// always either rejected whole (envelope errors) or imported partially
/// with an honest result — it never crashes and never applies garbage.
public enum SGSettingsBackupCodec {
    /// Hard cap on an imported file. A settings backup is a few KB; 5 MB
    /// leaves ample room for large favourite/dialog category lists while
    /// bounding the work a hostile file can cause.
    public static let maxImportSize = 5 * 1024 * 1024

    public static let fileExtension = "json"

    /// `Swiftgram-Settings-2026-12-07.json` — Android's analogue is
    /// `TurboSettingsFileName` (inventory §3.4).
    public static func defaultFileName(date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return "Swiftgram-Settings-\(formatter.string(from: date)).json"
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        // Unix seconds, NOT ISO-8601: Worker 13's `FavoriteMessagesStore`
        // encodes its dates this way, and the embedded FM section
        // (`categories[].createdAt`) must encode exactly as Worker 13's
        // own files do.
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }

    public static func encode(_ document: SGSettingsBackupDocument) throws -> Data {
        do {
            return try makeEncoder().encode(document)
        } catch {
            SGLogger.shared.log("SGSettingsBackup", "Encode failed: \(error)")
            throw SGSettingsBackupError.writeFailed(underlying: error)
        }
    }

    /// Decodes and validates. Returns the document plus non-fatal warnings
    /// (e.g. categories dropped as invalid). Throws on any envelope problem
    /// or on JSON that is not decodable at all.
    public static func decode(from data: Data) throws -> (document: SGSettingsBackupDocument, warnings: [String]) {
        if data.isEmpty {
            throw SGSettingsBackupError.emptyFile
        }
        if data.count > maxImportSize {
            throw SGSettingsBackupError.fileTooLarge(size: data.count, limit: maxImportSize)
        }

        // R4 fix (2026-12-07): the synthesized `Codable` init uses the
        // struct's default values for MISSING keys, so a bare `{}` decoded
        // successfully — `format`/`formatVersion`/`app` all defaulted to
        // the correct values and the envelope guards below passed
        // vacuously, and the (then non-optional) `dialogCategories`
        // defaulted to `[]`, which a restore would have applied as a
        // wipe. The envelope keys must therefore be PRESENT in the file,
        // not merely equal to the expected values when present.
        // (Non-dictionary top levels still fall through to the decoder
        // below, which rejects them as invalid JSON.)
        if let topObject = try? JSONSerialization.jsonObject(with: data),
           let top = topObject as? [String: Any] {
            guard top["format"] != nil else {
                throw SGSettingsBackupError.wrongFormatIdentifier(found: nil)
            }
            guard top["formatVersion"] != nil else {
                throw SGSettingsBackupError.unsupportedFormatVersion(found: nil)
            }
            guard top["app"] != nil else {
                throw SGSettingsBackupError.wrongAppIdentifier(found: nil)
            }
            // Audit 14 L3: an envelope-only file must not "restore"
            // nothing and report success.
            guard top["settings"] != nil, top["exportedAt"] != nil else {
                throw SGSettingsBackupError.invalidJSON(underlying: DecodingError.dataCorrupted(DecodingError.Context(codingPath: [], debugDescription: "Backup is missing its settings or export date.")))
            }
        }

        // Audit 14 M4: lossy per-key decoding. One wrong-typed settings
        // value (null, nested object, [1,2], ...) used to fail the
        // whole document decode, contradicting the per-key skip+count
        // contract. Strip unsupported values up front, with warnings,
        // and decode the sanitised document. A malformed ghost section
        // is dropped the same way instead of rejecting the file.
        var decodeWarnings: [String] = []
        var decodeData = data
        if let topObject = try? JSONSerialization.jsonObject(with: data),
           var top = topObject as? [String: Any] {
            var changed = false
            if let settings = top["settings"] as? [String: Any] {
                var sanitised: [String: Any] = [:]
                for (key, value) in settings {
                    if Self.isSupportedSettingsValue(value) {
                        sanitised[key] = value
                    } else {
                        decodeWarnings.append("Skipped setting \(key): unsupported value type.")
                        changed = true
                    }
                }
                top["settings"] = sanitised
            } else if top["settings"] != nil {
                top["settings"] = [String: Any]()
                decodeWarnings.append("Settings section was malformed and was skipped.")
                changed = true
            }
            if let ghost = top["ghost"], !(ghost is [String: Any]) {
                top.removeValue(forKey: "ghost")
                decodeWarnings.append("Ghost section was malformed and was skipped.")
                changed = true
            }
            if changed, let sanitisedData = try? JSONSerialization.data(withJSONObject: top) {
                decodeData = sanitisedData
            }
        }

        let decoded: SGSettingsBackupDocument
        do {
            decoded = try makeDecoder().decode(SGSettingsBackupDocument.self, from: decodeData)
        } catch {
            SGLogger.shared.log("SGSettingsBackup", "Decode failed: \(error)")
            throw SGSettingsBackupError.invalidJSON(underlying: error)
        }

        guard decoded.format == SGSettingsBackupDocument.formatIdentifier else {
            throw SGSettingsBackupError.wrongFormatIdentifier(found: decoded.format)
        }
        guard decoded.formatVersion == SGSettingsBackupDocument.currentFormatVersion else {
            throw SGSettingsBackupError.unsupportedFormatVersion(found: decoded.formatVersion)
        }
        guard decoded.app == SGSettingsBackupDocument.appIdentifier else {
            throw SGSettingsBackupError.wrongAppIdentifier(found: decoded.app)
        }

        var document = decoded
        var warnings: [String] = decodeWarnings

        // Validate the favourite-messages section (Worker 13's shape):
        // drop categories with an empty id/name, drop tags with zero ids
        // or no categories, and drop the whole section when its version
        // is newer than this build understands (Worker 13's `importBackup`
        // would return nil for it anyway — failing here keeps the reason
        // in the warnings instead of silently importing nothing).
        if var favoriteMessages = document.favoriteMessages {
            // Audit 14 L4: require exactly the understood version;
            // 0/negative used to import and then vanish on next load.
            if favoriteMessages.sgFavoriteMessagesBackupVersion != FavoriteMessagesBackupSchema.backupVersion {
                warnings.append("Dropped the favourite-message section: backup version \(favoriteMessages.sgFavoriteMessagesBackupVersion) is not understood by this build (\(FavoriteMessagesBackupSchema.backupVersion)).")
                document.favoriteMessages = nil
            } else {
                let validCategories = favoriteMessages.categories.filter { category in
                    guard !category.id.trimmingCharacters(in: .whitespaces).isEmpty,
                          !category.name.trimmingCharacters(in: .whitespaces).isEmpty else {
                        warnings.append("Dropped a favourite-message category with an empty id or name.")
                        return false
                    }
                    return true
                }
                // Audit 14 L4/M3: dedupe category ids (first wins)
                // and cap counts inside the 5 MB envelope.
                var seenCategoryIds = Set<String>()
                let dedupedCategories = validCategories.filter { category in
                    if seenCategoryIds.contains(category.id) {
                        warnings.append("Dropped a duplicate favourite-message category.")
                        return false
                    }
                    seenCategoryIds.insert(category.id)
                    return true
                }
                let cappedCategories = Array(dedupedCategories.prefix(1000))
                if cappedCategories.count != dedupedCategories.count {
                    warnings.append("Favourite-message categories were truncated to 1000.")
                }
                let knownIds = Set(cappedCategories.map(\.id))
                let validTags = favoriteMessages.tags.filter { tag in
                    guard tag.peerId != 0 && tag.messageId != 0, !tag.categoryIds.isEmpty else {
                        warnings.append("Dropped a favourite-message tag with an invalid message reference or no categories.")
                        return false
                    }
                    return true
                }.map { tag -> FavoriteMessagesBackupSchema.TagEntry in
                    var tag = tag
                    let kept = tag.categoryIds.filter { knownIds.contains($0) }
                    if kept.count != tag.categoryIds.count {
                        warnings.append("Dropped \(tag.categoryIds.count - kept.count) unknown category reference(s) from a favourite-message tag.")
                    }
                    tag.categoryIds = kept
                    return tag
                }.filter { !$0.categoryIds.isEmpty }
                favoriteMessages.categories = cappedCategories
                favoriteMessages.tags = Array(validTags.prefix(10000))
                if favoriteMessages.tags.count != validTags.count {
                    warnings.append("Favourite-message tags were truncated to 10000.")
                }
                document.favoriteMessages = favoriteMessages
            }
        }

        // Validate dialog categories the same way (when present).
        if let dialogCategories = document.dialogCategories {
            var seenDialogIds = Set<String>()
            let validDialogCategories = dialogCategories.filter { category in
                guard !category.id.trimmingCharacters(in: .whitespaces).isEmpty,
                      !category.title.trimmingCharacters(in: .whitespaces).isEmpty else {
                    warnings.append("Dropped a dialog category with an empty id or title.")
                    return false
                }
                guard !seenDialogIds.contains(category.id) else {
                    warnings.append("Dropped a duplicate dialog category.")
                    return false
                }
                seenDialogIds.insert(category.id)
                return true
            }.map { category -> SGDialogCategory in
                var category = category
                // Audit 14 L4/M3: drop peerId 0, dedupe, cap.
                var seenPeerIds = Set<Int64>()
                category.peerIds = Array(category.peerIds.filter { peerId in
                    peerId != 0 && seenPeerIds.insert(peerId).inserted
                }.prefix(10000))
                return category
            }
            document.dialogCategories = Array(validDialogCategories.prefix(1000))
        }

        return (document, warnings)
    }

    /// Audit 14 M4: shapes `SGBackupValue` can decode. Anything else in
    /// the settings dictionary is stripped before decoding.
    private static func isSupportedSettingsValue(_ value: Any) -> Bool {
        switch value {
        case is NSNumber, is String:
            return true
        case let array as [Any]:
            return array.allSatisfy { $0 is String }
        case let dict as [String: Any]:
            return dict.values.allSatisfy { $0 is NSNumber || $0 is String }
        default:
            return false
        }
    }
}
