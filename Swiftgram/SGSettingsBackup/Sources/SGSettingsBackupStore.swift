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
///   [.json], asCopy: true)` with security-scoped URL access, exactly as
///   `ICloudResources` does for its scoped reads.
public final class SGSettingsBackupStore: NSObject {

    public static let shared = SGSettingsBackupStore()

    /// `UserDefaults` keys for the "last saved / restored" labels.
    public static let lastExportDateKey = "sgSettingsBackupLastExportDate"
    public static let lastImportDateKey = "sgSettingsBackupLastImportDate"

    /// Called on the main queue when an import finishes (or fails).
    /// Retained by the presenting controller for the picker's lifetime.
    public var onImportCompleted: ((Result<SGSettingsBackupApplyResult, SGSettingsBackupError>) -> Void)?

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
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(SGSettingsBackupCodec.defaultFileName())
        do {
            try data.write(to: url, options: .atomic)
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
            try? FileManager.default.removeItem(at: fileURL)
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
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [UTType.json], asCopy: true)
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
        if let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
           let fileSize = attributes[.size] as? NSNumber,
           fileSize.intValue > SGSettingsBackupCodec.maxImportSize {
            self.finishImport(with: .failure(.fileTooLarge(size: fileSize.intValue, limit: SGSettingsBackupCodec.maxImportSize)))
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
        let result = SGSettingsBackupSnapshot.apply(decoded.document, warnings: decoded.warnings)
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastImportDateKey)
        self.finishImport(with: .success(result))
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
