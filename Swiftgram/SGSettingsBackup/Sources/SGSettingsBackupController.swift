import UIKit

/// Backup & Restore screen (Android: `TurboBackupRestore` / KRGram backup
/// rows, inventory §3.4 settings hub + §3.5 K1 — one hub, not two).
///
/// A plain `UITableViewController`: this module deliberately does not depend
/// on `SGItemListUI` / `AccountContext` / `TelegramCore`, so the codec/store
/// stay testable without the app stack. Because it is not a Telegram
/// `ViewController` it cannot be pushed with `pushControllerImpl`; the
/// settings hub presents it modally in its own `UINavigationController`
/// (see `SGSettingsController` `.backupRestore`) and this screen adds a
/// Done button for that case.
///
/// Three actions, matching Android's `TurboSaveSetting` /
/// `TurboRestoreSetting` / `TurboResetSetting`:
/// - Save: share sheet with a `Swiftgram-Settings-<date>.json` file, then
///   a "Settings saved" confirmation (Android `TurboSettingsSaved`).
/// - Restore: system file picker for a `.json` backup, validation, then a
///   "Settings restored" confirmation with a restart offer.
/// - Reset: confirmed destructive reset to defaults, then a restart offer.
///
/// Hidden chats, hidden accounts and passcodes are never in a backup file
/// and are never touched by Reset; both notices on this screen say so.
public final class SGSettingsBackupController: UITableViewController {

    private enum Section: Int, CaseIterable {
        case save
        case restore
        case reset
    }

    private enum Row: Int {
        case action
        case status
    }

    private let store = SGSettingsBackupStore.shared

    public init() {
        super.init(style: .insetGrouped)
        self.title = SGSettingsBackupStrings.title
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        // Presented modally in its own navigation controller from
        // `SGSettingsController` (it is a plain `UITableViewController`,
        // not a Telegram `ViewController`, so it cannot be pushed onto the
        // settings stack): offer a Done button to dismiss. When pushed
        // onto an existing stack instead, the back button serves this role
        // and no Done button is added.
        if self.navigationController?.viewControllers.first == self, self.navigationController?.presentingViewController != nil {
            self.navigationItem.leftBarButtonItem = UIBarButtonItem(barButtonSystemItem: .done, target: self, action: #selector(self.donePressed))
        }
    }

    @objc private func donePressed() {
        self.dismiss(animated: true)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - Table

    public override func numberOfSections(in tableView: UITableView) -> Int {
        return Section.allCases.count
    }

    public override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        return 2
    }

    public override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let section = Section(rawValue: indexPath.section) ?? .save
        if indexPath.row == Row.action.rawValue {
            let cell = tableView.dequeueReusableCell(withIdentifier: "action") ?? UITableViewCell(style: .default, reuseIdentifier: "action")
            switch section {
            case .save:
                cell.textLabel?.text = SGSettingsBackupStrings.saveRow
                cell.textLabel?.textColor = .systemBlue
                cell.accessoryType = .disclosureIndicator
            case .restore:
                cell.textLabel?.text = SGSettingsBackupStrings.restoreRow
                cell.textLabel?.textColor = .systemBlue
                cell.accessoryType = .disclosureIndicator
            case .reset:
                cell.textLabel?.text = SGSettingsBackupStrings.resetRow
                cell.textLabel?.textColor = .systemRed
                cell.accessoryType = .none
            }
            return cell
        } else {
            let cell = tableView.dequeueReusableCell(withIdentifier: "status") ?? UITableViewCell(style: .default, reuseIdentifier: "status")
            cell.selectionStyle = .none
            switch section {
            case .save:
                if let date = store.lastExportDate {
                    cell.textLabel?.text = SGSettingsBackupStrings.lastSaved(SGSettingsBackupStrings.formattedDate(date))
                } else {
                    cell.textLabel?.text = SGSettingsBackupStrings.neverSaved
                }
            case .restore:
                if let date = store.lastImportDate {
                    cell.textLabel?.text = SGSettingsBackupStrings.lastRestored(SGSettingsBackupStrings.formattedDate(date))
                } else {
                    cell.textLabel?.text = SGSettingsBackupStrings.neverRestored
                }
            case .reset:
                cell.textLabel?.text = SGSettingsBackupStrings.resetNotice
                cell.textLabel?.numberOfLines = 0
            }
            cell.textLabel?.font = .preferredFont(forTextStyle: .footnote)
            cell.textLabel?.textColor = .secondaryLabel
            return cell
        }
    }

    public override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        switch Section(rawValue: section) ?? .save {
        case .save:
            return SGSettingsBackupStrings.saveNotice
        case .restore:
            return SGSettingsBackupStrings.restoreNotice
        case .reset:
            return nil
        }
    }

    public override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard indexPath.row == Row.action.rawValue else {
            return
        }
        switch Section(rawValue: indexPath.section) ?? .save {
        case .save:
            self.saveTapped(sourceView: tableView.cellForRow(at: indexPath))
        case .restore:
            self.restoreTapped()
        case .reset:
            self.resetTapped()
        }
    }

    // MARK: - Actions

    private func saveTapped(sourceView: UIView?) {
        store.presentExport(from: self, sourceView: sourceView) { [weak self] completed in
            guard let self, completed else {
                return
            }
            self.tableView.reloadData()
            let alert = UIAlertController(
                title: SGSettingsBackupStrings.savedTitle,
                message: SGSettingsBackupStrings.savedText,
                preferredStyle: .alert
            )
            alert.addAction(UIAlertAction(title: "OK", style: .default))
            self.present(alert, animated: true)
        }
    }

    private func restoreTapped() {
        store.onImportCompleted = { [weak self] result in
            guard let self else {
                return
            }
            self.store.onImportCompleted = nil
            self.tableView.reloadData()
            switch result {
            case let .success(applyResult):
                let skipped = applyResult.settingsSkippedUnknownKey + applyResult.settingsSkippedWrongType + applyResult.settingsSkippedReadOnly
                self.presentRestoredConfirmation(applied: applyResult.settingsApplied, skipped: skipped, warnings: applyResult.warnings, skippedSections: applyResult.skippedSections)
            case let .failure(error):
                if case .cancelled = error {
                    return
                }
                SGSettingsBackupStrings.presentError(error, from: self)
            }
        }
        store.presentImport(from: self)
    }

    private func resetTapped() {
        let alert = UIAlertController(
            title: SGSettingsBackupStrings.resetConfirmTitle,
            message: SGSettingsBackupStrings.resetConfirmText,
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: SGSettingsBackupStrings.cancel, style: .cancel))
        alert.addAction(UIAlertAction(title: SGSettingsBackupStrings.resetRow, style: .destructive) { [weak self] _ in
            SGSettingsBackupSnapshot.resetAll()
            guard let self else {
                return
            }
            self.tableView.reloadData()
            self.presentRestartOffer(title: SGSettingsBackupStrings.resetDoneTitle, message: SGSettingsBackupStrings.resetDoneText)
        })
        self.present(alert, animated: true)
    }

    // MARK: - Confirmations

    private func presentRestoredConfirmation(applied: Int, skipped: Int, warnings: [String], skippedSections: [String]) {
        var message = SGSettingsBackupStrings.restoredText(applied: applied, skipped: skipped)
        let extras = warnings + skippedSections
        if !extras.isEmpty {
            message += "\n\n" + extras.joined(separator: "\n")
        }
        self.presentRestartOffer(title: SGSettingsBackupStrings.restoredTitle, message: message)
    }

    /// Restart offer following the existing `SGSettingsController`
    /// `askForRestart` pattern (Undo overlay with a "Restart Now" action
    /// that calls `exit(0)`). A plain alert is used here because this
    /// controller has no `ItemListController` / `UndoOverlayController`
    /// context; the behaviour — restart now, or later — is identical.
    private func presentRestartOffer(title: String, message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: SGSettingsBackupStrings.later, style: .cancel))
        alert.addAction(UIAlertAction(title: SGSettingsBackupStrings.restartNow, style: .default) { _ in
            exit(0)
        })
        self.present(alert, animated: true)
    }
}
