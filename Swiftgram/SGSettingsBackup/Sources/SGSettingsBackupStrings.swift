import Foundation
import UIKit

/// English strings for the Backup & Restore screen.
///
/// These are literals, not `i18n(…)` lookups, on purpose: this module has
/// no `PresentationData` / language context (it is a plain `UIViewController`
/// pushed from `SGSettingsController`), and `i18n` returns the raw key when
/// a string is missing — which would put `Settings.BackupRestore.Title` on
/// screen instead of English. The proposed localizable keys for each string
/// are listed in the comment above it; the strings owner should add them to
/// `SGLocalizable.strings` and this file should switch to `i18n` then.
/// (Patch proposal `w12-sgsettingscontroller-backup-entry.patch` lists the
/// same keys.)
public enum SGSettingsBackupStrings {
    // Key: Settings.BackupRestore.Title
    public static let title = "Backup & Restore"
    // Key: Settings.BackupRestore.Save
    public static let saveRow = "Save Settings…"
    // Key: Settings.BackupRestore.Save.Notice
    public static let saveNotice = "Saves your Swiftgram settings, ghost mode, favourite-message categories and dialog categories to a file on this device. Hidden chats, hidden accounts and passcodes are never included."
    // Key: Settings.BackupRestore.LastSaved
    public static func lastSaved(_ date: String) -> String { "Last saved: \(date)" }
    // Key: Settings.BackupRestore.NeverSaved
    public static let neverSaved = "Not saved yet"
    // Key: Settings.BackupRestore.Saved
    public static let savedTitle = "Settings saved"
    // Key: Settings.BackupRestore.Saved.Text
    public static let savedText = "Your settings were saved to the file you chose."
    // Key: Settings.BackupRestore.Restore
    public static let restoreRow = "Restore Settings…"
    // Key: Settings.BackupRestore.Restore.Notice
    public static let restoreNotice = "Restores settings from a backup file. Settings in the file replace your current settings; favourite-message and dialog categories replace the stored lists. Restart the app afterwards to apply everything."
    // Key: Settings.BackupRestore.LastRestored
    public static func lastRestored(_ date: String) -> String { "Last restored: \(date)" }
    // Key: Settings.BackupRestore.NeverRestored
    public static let neverRestored = "Not restored yet"
    // Key: Settings.BackupRestore.Restore.Confirm.Title
    public static let restoreConfirmTitle = "Restore this backup?"
    // Key: Settings.BackupRestore.Restore.Confirm.Text
    public static func restoreConfirmText(date: String, sections: String) -> String {
        "Backup from \(date): \(sections). Settings in the file replace your current settings and categories replace the stored lists. This cannot be undone."
    }
    // Key: Settings.BackupRestore.Restored
    public static let restoredTitle = "Settings restored"
    // Key: Settings.BackupRestore.Restored.Text
    public static func restoredText(applied: Int, skipped: Int) -> String {
        if skipped > 0 {
            return "\(applied) settings restored, \(skipped) skipped. Restart the app to apply them."
        }
        return "\(applied) settings restored. Restart the app to apply them."
    }
    // Key: Settings.BackupRestore.RestartNow
    public static let restartNow = "Restart Now"
    // Key: Settings.BackupRestore.Later
    public static let later = "Later"
    // Key: Settings.BackupRestore.Reset
    public static let resetRow = "Reset All Settings"
    // Key: Settings.BackupRestore.Reset.Notice
    public static let resetNotice = "Resets all Swiftgram settings, ghost mode, favourite-message categories and dialog categories to their defaults. Your hidden chats, hidden accounts and passcodes are NOT affected."
    // Key: Settings.BackupRestore.Reset.Confirm.Title
    public static let resetConfirmTitle = "Reset all settings?"
    // Key: Settings.BackupRestore.Reset.Confirm.Text
    public static let resetConfirmText = "All Swiftgram settings will return to their defaults. This cannot be undone. Hidden chats and passcodes are not affected."
    // Key: Settings.BackupRestore.Reset.Done
    public static let resetDoneTitle = "Settings reset"
    // Key: Settings.BackupRestore.Reset.Done.Text
    public static let resetDoneText = "All settings were reset to their defaults. Restart the app to apply them."
    // Key: Common.Cancel (stock string; kept here so this module compiles standalone)
    public static let cancel = "Cancel"
    // Key: Settings.BackupRestore.Error.Title
    public static let errorTitle = "Couldn’t restore settings"

    public static func presentError(_ error: Error, from viewController: UIViewController) {
        let alert = UIAlertController(
            title: errorTitle,
            message: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription,
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        viewController.present(alert, animated: true)
    }

    public static func formattedDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
}
