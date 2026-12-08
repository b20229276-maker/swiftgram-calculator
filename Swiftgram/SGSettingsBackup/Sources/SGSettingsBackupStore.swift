import Foundation
import SGLogging
import UIKit
import UniformTypeIdentifiers

/// File handling for backup / restore: local files only, via the system
/// share sheet (export) and the system file picker (import).
///
/// - No iCloud: the export is written to a temporary file in the caches
///   directory and handed to `UIActivityViewController`; "Save to Files" in
///   the share sheet is the user's own choice, and the app never picks a
///   cloud container itself.
/// - No server: nothing is uploaded, nothing is fetched, no account is
///   involved. The file the user ends up with is plain JSON they can read.
/// - Import uses `UIDocumentPickerViewController(forOpeningContentTypes:
///   [.json], asCopy: false)` with security-scoped URL access: the picked
///   file is size-checked in place before any read, so picking a multi-GB
///   file cannot fill the container with a copy first (deep-04 M8).
public final class SGSettingsBackupStore: NSObject {

    public static let shared = SGSettingsBackupStore()

    /// `UserDefaults` keys for the "last saved / restored" labels.
    public static let lastExportDateKey = "sgSettingsBackupLastExportDate"
    public static let lastImportDateKey = "sgSettingsBackupLastImportDate"

    /// Called on the main queue when an import finishes (or fails).
    /// Retained by the presenting controller for the picker's lifetime.
    public var onImportCompleted: ((Result<SGSettingsBackupApplyResult, SGSettingsBackupError>) -> Void)?

    /// Audit 14 M5: when set, a decoded backup is NOT applied until
    /// this handler confirms. The handler receives the document (for a
    /// summary: export date, per-section counts) and must call the
    /// completion with true to apply or false to cancel. When nil,
    /// import applies immediately (previous behaviour).
    public var confirmImport: ((SGSettingsBackupDocument, @escaping (Bool) -> Void) -> Void)?

    private override init() {
        super.init()
    }

    public var lastExportDate: Date? {
        let interval = UserDefaults.standard.double(forKey: Self.lastExportDateKey)
        return interval > 0 ? Date(timeIntervalSince1970: interval) : nil
    }

    public var lastImportDate: Date? {
        let interval = UserDefaults.standard.double(forKey: Self.lastImportDateKey)
        return interval > 0 ? Date(timeIntervalSince1970: interval) : nil
    }

    // MARK: - Export

    public func exportData() throws -> Data {
        return try SGSettingsBackupCodec.encode(SGSettingsBackupSnapshot.snapshotDocument())
    }

    /// Writes the backup to a temporary file and returns its URL. The file
    /// lives in the caches directory and is deleted after the share sheet
    /// dismisses (see `presentExport`).
    public func exportFileURL() throws -> URL {
        let data = try exportData()
        // Audit 14 L5: unpredictable directory (a killed share must not
        // leave a plaintext backup at a guessable path) and complete
        // file protection. The user-visible filename is unchanged.
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("sg-settings-backup-\(UUID().uuidString)", isDirectory: true)
        let url = directory.appendingPathComponent(SGSettingsBackupCodec.defaultFileName())
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: url, options: [.atomic, .completeFileProtection])
        } catch {
            throw SGSettingsBackupError.writeFailed(underlying: error)
        }
        return url
    }

    /// Presents the share sheet for the exported file. `onShared` is called
    /// on dismissal with whether the user actually shared the file; on a
    /// successful share the "last saved" date is recorded and the temporary
    /// file removed; on dismiss without sharing the file is still removed,
    /// but no date is recorded.
    public func presentExport(from viewController: UIViewController, sourceView: UIView?, onShared: ((Bool) -> Void)? = nil) {
        let fileURL: URL
        do {
            fileURL = try exportFileURL()
        } catch {
            SGSettingsBackupStrings.presentError(error, from: viewController)
            return
        }
        let activityController = UIActivityViewController(activityItems: [fileURL], applicationActivities: nil)
        if let popover = activityController.popoverPresentationController {
            popover.sourceView = sourceView ?? viewController.view
            popover.sourceRect = (sourceView ?? viewController.view)?.bounds ?? .zero
        }
        activityController.completionWithItemsHandler = { _, completed, _, _ in
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
            if completed {
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastExportDateKey)
                SGLogger.shared.log("SGSettingsBackup", "Backup shared.")
            }
            onShared?(completed)
        }
        viewController.present(activityController, animated: true)
    }

    // MARK: - Import

    /// Presents the system file picker for a `.json` backup file.
    public func presentImport(from viewController: UIViewController) {
        // asCopy: false — no container copy before the size check in
        // importFile(at:) (deep-04 M8); the URL is read security-scoped.
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [UTType.json], asCopy: false)
        picker.delegate = self
        picker.allowsMultipleSelection = false
        viewController.present(picker, animated: true)
    }

    private func importFile(at url: URL) {
        let accessing = url.startAccessingSecurityScopedResource()
        defer {
            if accessing {
                url.stopAccessingSecurityScopedResource()
            }
        }
        // R4 fix: check the size BEFORE reading. `decode` enforces the
        // 5 MB cap, but `Data(contentsOf:)` would first load an arbitrarily
        // large picked file fully into memory; reject it up front.
        // Audit 14 L2: reject when the size cannot be determined
        // instead of falling through to an unbounded read.
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let fileSize = attributes[.size] as? NSNumber else {
            self.finishImport(with: .failure(.unreadableFile(underlying: NSError(domain: "SGSettingsBackup", code: 1, userInfo: [NSLocalizedDescriptionKey: "Could not determine the backup file size."]))))
            return
        }
        if fileSize.int64Value > Int64(SGSettingsBackupCodec.maxImportSize) {
            self.finishImport(with: .failure(.fileTooLarge(size: Int(clamping: fileSize.int64Value), limit: SGSettingsBackupCodec.maxImportSize)))
            return
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            self.finishImport(with: .failure(.unreadableFile(underlying: error)))
            return
        }
        let decoded: (document: SGSettingsBackupDocument, warnings: [String])
        do {
            decoded = try SGSettingsBackupCodec.decode(from: data)
        } catch let error as SGSettingsBackupError {
            self.finishImport(with: .failure(error))
            return
        } catch {
            self.finishImport(with: .failure(.invalidJSON(underlying: error)))
            return
        }
        let applyDecoded: () -> Void = { [weak self] in
            guard let self else {
                return
            }
            let result = SGSettingsBackupSnapshot.apply(decoded.document, warnings: decoded.warnings)
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastImportDateKey)
            self.finishImport(with: .success(result))
        }
        if let confirmImport = self.confirmImport {
            // Audit 14 M5: decode first, confirm, then apply.
            DispatchQueue.main.async {
                confirmImport(decoded.document) { confirmed in
                    if confirmed {
                        applyDecoded()
                    } else {
                        self.finishImport(with: .failure(.cancelled))
                    }
                }
            }
        } else {
            applyDecoded()
        }
    }

    private func finishImport(with result: Result<SGSettingsBackupApplyResult, SGSettingsBackupError>) {
        DispatchQueue.main.async {
            self.onImportCompleted?(result)
        }
    }
}

extension SGSettingsBackupStore: UIDocumentPickerDelegate {
    public func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first else {
            self.finishImport(with: .failure(.emptyFile))
            return
        }
        self.importFile(at: url)
    }

    public func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        self.finishImport(with: .failure(.cancelled))
    }
}
