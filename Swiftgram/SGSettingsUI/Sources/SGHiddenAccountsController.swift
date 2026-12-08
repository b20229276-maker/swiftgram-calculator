// MARK: Swiftgram
import Foundation
import UIKit
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import TelegramUIPreferences
import AccountContext
import SGHiddenAccounts

// MARK: - Hidden-accounts management screen (Worker 3 settings rows, H2)
//
// The Show side of hidden accounts. Hide is wired in the account
// context menu (`PeerInfoSettingsTabActions`); until this screen existed,
// a hidden account had no reveal path at all in-app — hide was one-way
// (APPLY_W4_W15_REPORT §1.4 ship-blocker, w10-report §5 item 9).
//
// Opened from the Swiftgram settings hub ("Hidden Accounts" disclosure).
// The hub gates opening behind the hidden-chats passcode when one is set
// (W10 §3.6: Show must be gated behind the hidden-chats passcode), so
// this screen itself performs no authentication — it only lists and
// unhides. When no passcode is set there is nothing to gate with and the
// screen opens directly.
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
    private let titleDisposables = DisposableDict<Int64>()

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
        self.reload()
    }

    @objc private func donePressed() {
        self.dismiss(animated: true)
    }

    @objc private func hiddenAccountsDidChange() {
        self.reload()
    }

    private func reload() {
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
