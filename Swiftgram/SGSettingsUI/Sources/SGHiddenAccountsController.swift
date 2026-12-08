// MARK: Swiftgram
import Foundation
import UIKit
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import TelegramUIPreferences
import AccountContext
import SGHiddenAccounts
import SGHiddenChats
import LocalizedPeerData

// MARK: - Hidden-accounts management screen (Worker 3 settings rows, H2)
//
// The Show side of hidden accounts. Hide is wired in the account
// context menu (`PeerInfoSettingsTabActions`); until this screen existed,
// a hidden account had no reveal path at all in-app — hide was one-way
// (APPLY_W4_W15_REPORT §1.4 ship-blocker, w10-report §5 item 9).
//
// Opened from the Swiftgram settings hub ("Hidden Accounts" disclosure).
// Audit 09 B3: this screen now gates ITSELF (safe by construction for
// any presenter) — when a hidden-chats passcode is set and the session
// is locked it lists nothing and prompts; dismissing the screen or
// backgrounding the app re-locks the session (`lockSession()` had zero
// callers, so one unlock used to open this screen for the rest of the
// process lifetime). When no passcode is set there is nothing to gate
// with and the screen opens directly, with a warning footer.
//
// Rows are the currently-hidden accounts only (the current account is
// never listed: it can never be hidden, and a stale store entry naming
// it is excluded here). Tapping a row asks for confirmation, then calls
// `setHidden(id, false)`; the account reappears in the switcher
// immediately (`SGHiddenAccounts.didChangeNotification` refreshes
// `PeerInfoScreen`). The screen does NOT switch to the shown account —
// it only makes it visible again.
//
// Account names are resolved the same way `SGHiddenChatListDataSource`
// does (`engine.data.get(Peer.Peer(id:))` → `displayTitle`); until a
// name resolves the row shows a placeholder. Nothing here is compiled
// on Linux — Mac/Xcode verification required (see
// `analysis/patches/apply-worker3-settings-rows.md`).
public final class SGHiddenAccountsController: UITableViewController {

    private let context: AccountContext
    private let strings: PresentationStrings
    private let displayOrder: PresentationPersonNameOrder
    private var rows: [(accountId: Int64, accountContext: AccountContext)] = []
    private var titleCache: [Int64: String] = [:]
    private let disposable = MetaDisposable()
    private let recordsDisposable = MetaDisposable()
    private let titleDisposables = DisposableDict<Int64>()
    private var isPrompting = false

    public init(context: AccountContext) {
        self.context = context
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        self.strings = presentationData.strings
        self.displayOrder = presentationData.nameDisplayOrder
        super.init(style: .plain)
        self.title = SGHiddenAccountStrings.hiddenAccounts
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        self.disposable.dispose()
        self.recordsDisposable.dispose()
        self.titleDisposables.dispose()
        NotificationCenter.default.removeObserver(self)
    }

    override public func viewDidLoad() {
        super.viewDidLoad()
        self.tableView.register(UITableViewCell.self, forCellReuseIdentifier: "SGHiddenAccountCell")
        self.navigationItem.leftBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .done, target: self, action: #selector(self.donePressed)
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(self.hiddenAccountsDidChange),
            name: SGHiddenAccounts.didChangeNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(self.appDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(self.appWillEnterForeground),
            name: UIApplication.willEnterForegroundNotification, object: nil
        )
        self.reload()
    }

    override public func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        self.gateIfNeeded()
    }

    override public func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        // Audit 09 B3: leaving this screen re-locks the hidden session,
        // so the next open prompts again instead of inheriting an
        // unlock from earlier in the process lifetime.
        if self.isBeingDismissed || self.navigationController?.isBeingDismissed == true || self.isMovingFromParent {
            HiddenChatPasscodeManager.shared.lockSession()
            self.rows = []
            self.titleCache = [:]
        }
    }

    @objc private func appDidEnterBackground() {
        // Audit 09 B3: backgrounding re-locks and clears the list, so
        // the app-switcher snapshot / next foreground cannot show
        // hidden account names without the passcode.
        HiddenChatPasscodeManager.shared.lockSession()
        self.rows = []
        self.titleCache = [:]
        if self.isViewLoaded {
            self.tableView.reloadData()
        }
    }

    @objc private func appWillEnterForeground() {
        if self.isViewLoaded && self.view.window != nil {
            self.gateIfNeeded()
        }
    }

    /// True when the list may be shown: no passcode set, or the
    /// passcode session is currently unlocked.
    private var mayReveal: Bool {
        let manager = HiddenChatPasscodeManager.shared
        return !manager.hasPasscode || manager.isSessionUnlocked
    }

    private func gateIfNeeded() {
        guard !self.mayReveal, !self.isPrompting, self.presentedViewController == nil else {
            if self.mayReveal {
                self.reload()
            }
            return
        }
        self.isPrompting = true
        let prompt = HiddenChatPasscodePromptViewController(manager: .shared, title: SGHiddenAccountStrings.hiddenAccounts) { [weak self] result in
            guard let self else {
                return
            }
            self.isPrompting = false
            if result == .authenticated {
                self.reload()
            } else {
                self.dismiss(animated: true)
            }
        }
        self.present(prompt, animated: true)
    }

    @objc private func donePressed() {
        self.dismiss(animated: true)
    }

    @objc private func hiddenAccountsDidChange() {
        self.reload()
    }

    private func reload() {
        guard self.mayReveal else {
            self.rows = []
            self.titleCache = [:]
            if self.isViewLoaded {
                self.tableView.reloadData()
            }
            return
        }
        // Audit 09 B7: prune stale hidden/muted ids against ALL account
        // records (including logged-out ones) so the settings count
        // and this list cannot disagree forever.
        self.recordsDisposable.set((self.context.sharedContext.accountManager.accountRecords()
        |> take(1)
        |> deliverOnMainQueue).start(next: { view in
            _ = SGHiddenAccounts.shared.pruneStaleIds(liveAccountRecordIds: Set(view.records.map { $0.id.int64 }))
        }))
        let currentAccountId = self.context.account.id.int64
        self.disposable.set((self.context.sharedContext.activeAccountContexts
        |> take(1)
        |> deliverOnMainQueue).start(next: { [weak self] _, accounts, _ in
            guard let self else {
                return
            }
            let hidden = SGHiddenAccounts.shared.hiddenAccountIds
            self.rows = accounts
                .filter { hidden.contains($0.0.int64) && $0.0.int64 != currentAccountId }
                .map { (accountId: $0.0.int64, accountContext: $0.1) }
            // Drop cached titles for accounts no longer listed (renamed
            // / unhidden accounts must not show stale names).
            let listedIds = Set(self.rows.map(\.accountId))
            self.titleCache = self.titleCache.filter { listedIds.contains($0.key) }
            self.tableView.reloadData()
            for row in self.rows where self.titleCache[row.accountId] == nil {
                self.resolveTitle(for: row)
            }
        }))
    }

    private func resolveTitle(for row: (accountId: Int64, accountContext: AccountContext)) {
        let peerId = row.accountContext.account.peerId
        self.titleDisposables.set((row.accountContext.engine.data.get(
            TelegramEngine.EngineData.Item.Peer.Peer(id: peerId)
        )
        |> deliverOnMainQueue).start(next: { [weak self] peer in
            guard let self else {
                return
            }
            let title = peer?.displayTitle(strings: self.strings, displayOrder: self.displayOrder)
                ?? "Account \(row.accountId)"
            self.titleCache[row.accountId] = title
            if let index = self.rows.firstIndex(where: { $0.accountId == row.accountId }) {
                self.tableView.reloadRows(at: [IndexPath(row: index, section: 0)], with: .none)
            }
        }), forKey: row.accountId)
    }

    // MARK: - Table

    override public func numberOfSections(in tableView: UITableView) -> Int {
        return 1
    }

    override public func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        return max(self.rows.count, 1)
    }

    override public func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "SGHiddenAccountCell", for: indexPath)
        if self.rows.isEmpty {
            cell.textLabel?.text = "No hidden accounts"
            cell.textLabel?.textColor = .secondaryLabel
            cell.accessoryType = .none
            cell.selectionStyle = .none
        } else {
            let row = self.rows[indexPath.row]
            cell.textLabel?.text = self.titleCache[row.accountId] ?? "Hidden account"
            cell.textLabel?.textColor = .label
            cell.accessoryType = .disclosureIndicator
            cell.selectionStyle = .default
        }
        return cell
    }

    override public func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        // Audit 09 B3(3): with no passcode this screen is ungated —
        // say so instead of implying protection that does not exist.
        if !HiddenChatPasscodeManager.shared.hasPasscode {
            return "No hidden-chats passcode is set, so anyone holding the unlocked phone can show hidden accounts. Set a passcode in Swiftgram settings to protect this screen."
        }
        guard !self.rows.isEmpty else {
            return nil
        }
        return "Tap an account to show it again. It will reappear in the account list."
    }

    override public func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard !self.rows.isEmpty else {
            return
        }
        let row = self.rows[indexPath.row]
        let name = self.titleCache[row.accountId] ?? "this account"
        let alert = UIAlertController(
            title: SGHiddenAccountStrings.showAccount,
            message: "Show \(name)? It will reappear in the account list.",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: SGHiddenAccountStrings.showAccount, style: .default, handler: { [weak self] _ in
            guard let self else {
                return
            }
            // `setHidden(id, false)` cannot refuse: refusing only
            // applies to hiding the current account, and the current
            // account is never listed here.
            _ = SGHiddenAccounts.shared.setHidden(row.accountId, hidden: false, currentAccountId: self.context.account.id.int64)
            self.reload()
        }))
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        self.present(alert, animated: true)
    }
}
