import Foundation
import UIKit

// MARK: - Hidden-chats reveal (Android §3.2 H1, H3; Worker 9)
//
// ==========================================================================
// THE REVEAL GESTURE (iOS equivalent of Android H3) — READ THIS FIRST
// ==========================================================================
// Android (ARSC `0x7f102f93`):
//   ". Long press on the button marked with blue arrow to access hidden
//    accounts.\n\n. Long press on the buttons marked with red arrows to
//    access hidden chats."
// iOS has no arrow-marked buttons, so the equivalent gesture chosen for
// this port — the one this file implements and the patch
// `w9-TabBarController.patch.txt` wires in — is:
//
//   LONG-PRESS ON THE SETTINGS TAB BAR ITEM
//   → hidden-chats passcode prompt
//   → the hidden-chats list.
//
// Concretely: the tab bar already delivers a long-press / context gesture
// per tab (`TabBarComponent.Item.contextAction`, delivered as
// `TabBarController.loadDisplayNode`'s `contextAction` closure and then as
// `controllers[index].tabBarItemContextAction(sourceView:gesture:)` —
// `submodules/TabBarUI/Sources/TabBarController.swift`). The patch
// intercepts that delivery when the pressed tab is the Settings tab
// (the account-settings controller, `TelegramRootController.swift:254`,
// `PeerInfoScreenImpl(isSettings: true)`) and calls
// `HiddenChatRevealHandler.handleSettingsTabLongPress(from:)` instead of
// the default context action. A normal tap on Settings still opens
// Settings; only the long-press reveals hidden chats. Nothing about the
// gesture is discoverable on screen — that is the point, and it matches
// Android, where the gesture is only documented in a help screen.
//
// If no passcode is set yet, the long-press offers setup (with the H4
// warning) instead of the prompt. If a passcode is set, the prompt must
// succeed before the list appears; cancelling leaves no trace.
// ==========================================================================
//
// This file also owns the "Hide chat" / "Unhide chat" actions (H1) that
// add/remove a dialog from Worker 8's `HiddenChatStore`, and the
// passcode-gated hidden-chats list screen itself (the sole
// `HiddenChatFilter.VisibilityContext.hiddenList` context).

// MARK: - Window-hierarchy presentation (shared by reveal / hide / lock gate)
//
// Why this exists: the reveal gesture fires on the Settings tab
// controller while another tab is selected. Telegram's tab bar only
// parents the selected tab (`TabBarControllerImpl` addChild /
// removeFromParent on switch), so at that moment the Settings
// controller has no parent, no navigation controller, and its view is
// in no window. Presenting from it is silently dropped: Display's
// `ViewController.present` forwards to
// `view.window?.rootViewController`, which is nil off-window. The same
// drop hits any caller whose presenter is off-window or already
// presenting — Display forwards every native presentation to the
// window root, so the *root's* presented chain is the real one and
// walking the caller's own `presentedViewController` sees nothing.
//
// `sgPresentInWindowHierarchy` therefore:
// 1. Finds the window through the presenter's ancestry (presenter →
//    parent / navigation / tab / presenting chain). The caller must
//    supply a presenter that reaches a window this way —
//    PeerInfoScreen passes the main-window controller for the reveal
//    gesture, since the Settings controller itself cannot. This
//    module is also linked into the NotificationService extension,
//    so it must not use `UIApplication.shared` to go window-hunting
//    on its own.
// 2. Walks the window root's presented chain to the topmost modal
//    and presents from there, descending into navigation / tab
//    containers (never presenting from a `UINavigationController`
//    itself: Display's subclass traps in `present`).
// 3. Retries briefly while a presentation / dismissal is in flight
//    (e.g. presenting setup from an alert action handler, while the
//    alert is still dismissing), and verifies the presentation
//    actually took — a dropped presentation retries, then reports
//    through `onFailure` so callers can always run their completion
//    handlers instead of hanging.
// 4. Refuses to stack on an alert, or a second passcode prompt /
//    setup over one already on screen (reported via `onFailure`).

private enum SGWindowPresenterResolution {
    case ready(UIViewController)
    case retry
    case unavailable
}

private func sgResolveWindowPresenter(from presenter: UIViewController?,
                                      presenting viewController: UIViewController) -> SGWindowPresenterResolution {
    var window: UIWindow?
    var current = presenter
    var ancestrySteps = 0
    while let controller = current, ancestrySteps < 64 {
        ancestrySteps += 1
        if let candidate = controller.viewIfLoaded?.window {
            window = candidate
            break
        }
        if let candidate = controller.presentedViewController?.viewIfLoaded?.window {
            window = candidate
            break
        }
        current = controller.parent
            ?? controller.navigationController
            ?? controller.tabBarController
            ?? controller.presentingViewController
    }
    guard let rootViewController = window?.rootViewController else {
        return .retry
    }
    var top = rootViewController
    var steps = 0
    while steps < 64 {
        steps += 1
        if top.isBeingDismissed || top.isBeingPresented {
            return .retry
        }
        if let presented = top.presentedViewController {
            if presented.isBeingDismissed {
                return .retry
            }
            top = presented
            continue
        }
        if let navigationController = top as? UINavigationController,
           let visible = navigationController.visibleViewController {
            top = visible
            continue
        }
        if let tabBarController = top as? UITabBarController,
           let selected = tabBarController.selectedViewController {
            top = selected
            continue
        }
        break
    }
    if top === viewController || top is UIAlertController || top is UINavigationController {
        return .unavailable
    }
    let presentingPasscode = viewController is HiddenChatPasscodePromptViewController
        || viewController is HiddenChatPasscodeSetupViewController
    let topIsPasscode = top is HiddenChatPasscodePromptViewController
        || top is HiddenChatPasscodeSetupViewController
    if presentingPasscode && topIsPasscode {
        return .unavailable
    }
    guard top.viewIfLoaded?.window != nil else {
        return .retry
    }
    return .ready(top)
}

/// Present `viewController` from the topmost controller actually in
/// the window hierarchy reachable from `presenter` (see the block
/// comment above). `onFailure` runs exactly once if the presentation
/// cannot be made; it does not run on success.
func sgPresentInWindowHierarchy(_ viewController: UIViewController,
                                from presenter: UIViewController?,
                                onFailure: @escaping () -> Void = {}) {
    sgPresentInWindowHierarchy(viewController, from: presenter, attempt: 0, onFailure: onFailure)
}

private func sgPresentInWindowHierarchy(_ viewController: UIViewController,
                                        from presenter: UIViewController?,
                                        attempt: Int,
                                        onFailure: @escaping () -> Void) {
    // Bounded: ~1s of 50ms retries covers a dismissal animation.
    let maxAttempts = 20
    if !Thread.isMainThread {
        DispatchQueue.main.async {
            sgPresentInWindowHierarchy(viewController, from: presenter, attempt: attempt, onFailure: onFailure)
        }
        return
    }
    switch sgResolveWindowPresenter(from: presenter, presenting: viewController) {
    case .unavailable:
        onFailure()
    case .retry:
        guard attempt < maxAttempts else {
            onFailure()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            sgPresentInWindowHierarchy(viewController, from: presenter, attempt: attempt + 1, onFailure: onFailure)
        }
    case .ready(let topPresenter):
        topPresenter.present(viewController, animated: true)
        // UIKit drops some presentations silently (presenter already
        // presenting, mid-transition, off-window). Verify on the next
        // runloop that this one took; if not, retry / report failure
        // instead of leaving the caller's completion hanging.
        DispatchQueue.main.async {
            if viewController.presentingViewController != nil
                || viewController.viewIfLoaded?.window != nil {
                return
            }
            guard attempt < maxAttempts else {
                onFailure()
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                sgPresentInWindowHierarchy(viewController, from: presenter, attempt: attempt + 1, onFailure: onFailure)
            }
        }
    }
}

/// What the hidden-chats list needs from its TelegramUI host. The module
/// owns no peer titles, avatars, or chat-opening code — the host supplies
/// them. Peer identity is the raw `Int64` (`PeerId.toInt64()`), per Worker 8.
public protocol HiddenChatListDataSource: AnyObject {
    /// Display name for a hidden peer (chat title / contact name).
    func displayName(forPeerIdValue peerIdValue: Int64) -> String?
    /// Open the chat. Called only after the lock gate (if any) has passed.
    func openChat(peerIdValue: Int64, from presenter: UIViewController)
}

/// Entry point for the reveal gesture. One instance per account; the host
/// (see `w9-TabBarController.patch.txt`) keeps it and calls
/// `handleSettingsTabLongPress(from:)` from the Settings-tab long-press.
public final class HiddenChatRevealHandler {

    private let passcodeManager: HiddenChatPasscodeManager
    private let store: HiddenChatStore
    private let lockManager: HiddenChatLockManager
    private weak var listDataSource: HiddenChatListDataSource?

    /// Human-readable description of the gesture, for a help / settings
    /// row (Worker 3 owns settings UI; this is only the copy). Keep it in
    /// sync with the comment block at the top of this file.
    public static let gestureDescription =
        "Long-press the Settings tab, enter the hidden-chats passcode, and the hidden chats appear."

    public init(passcodeManager: HiddenChatPasscodeManager = .shared,
                store: HiddenChatStore,
                lockManager: HiddenChatLockManager = .shared,
                listDataSource: HiddenChatListDataSource) {
        self.passcodeManager = passcodeManager
        self.store = store
        self.lockManager = lockManager
        self.listDataSource = listDataSource
    }

    /// THE reveal gesture handler. Call from the Settings-tab long-press.
    /// `presenter` must reach a window through its ancestry (see
    /// `sgPresentInWindowHierarchy`): while another tab is selected the
    /// Settings controller itself is in no window, so the host passes
    /// the main-window controller instead.
    /// - If no passcode is set: offers passcode setup, then opens the list.
    /// - If a passcode is set: prompts; on success opens the list.
    /// - On cancel / wrong code: does nothing (no list, no error toast —
    ///   a failed reveal must be indistinguishable from a no-op).
    public func handleSettingsTabLongPress(from presenter: UIViewController) {
        if !self.passcodeManager.hasPasscode {
            self.offerSetup(from: presenter)
            return
        }
        let prompt = HiddenChatPasscodePromptViewController(manager: self.passcodeManager) { [weak self, weak presenter] result in
            guard let self, let presenter else {
                return
            }
            if result == .authenticated {
                self.presentHiddenList(from: presenter)
            }
        }
        sgPresentInWindowHierarchy(prompt, from: presenter)
    }

    private func offerSetup(from presenter: UIViewController) {
        let alert = UIAlertController(
            title: "Hidden Chats",
            message: "Hidden chats need a passcode first. \(HiddenChatStore.passcodeLossWarning)",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "Set Passcode", style: .default, handler: { [weak self, weak presenter] _ in
            guard let self, let presenter else {
                return
            }
            let setup = HiddenChatPasscodeSetupViewController(manager: self.passcodeManager, mode: .setup, store: self.store) { [weak self, weak presenter] result in
                guard let self, let presenter else {
                    return
                }
                if result == .done {
                    self.presentHiddenList(from: presenter)
                }
            }
            sgPresentInWindowHierarchy(setup, from: presenter)
        }))
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        sgPresentInWindowHierarchy(alert, from: presenter)
    }

    private func presentHiddenList(from presenter: UIViewController) {
        guard let dataSource = self.listDataSource else {
            return
        }
        let list = HiddenChatListViewController(
            store: self.store,
            passcodeManager: self.passcodeManager,
            lockManager: self.lockManager,
            dataSource: dataSource
        )
        let navigation = UINavigationController(rootViewController: list)
        navigation.modalPresentationStyle = .formSheet
        sgPresentInWindowHierarchy(navigation, from: presenter)
    }
}

// MARK: - Hide / unhide actions (H1)

/// One hide/unhide row for the chat context menu. The patch
/// `w9-ChatContextMenus.patch.txt` converts this into a real
/// `ContextMenuItem` inside `chatContextMenuItems(...)`
/// (`submodules/ChatListUI/Sources/ChatContextMenus.swift:83`).
public struct HiddenChatHideMenuAction {
    /// "Hide chat" / "Unhide chat" (ARSC `0x7f1015d5`, `0x7f102b02/03`).
    public let title: String
    /// True when tapping hides; false when tapping unhides.
    public let hides: Bool
    /// Performs the change. Presents a passcode prompt from `presenter`
    /// first when the list is cryptor-locked (see below).
    public let perform: (_ presenter: UIViewController) -> Void
}

public enum HiddenChatHideActions {

    /// Descriptor for the context-menu row for one dialog.
    /// - Parameters:
    ///   - peerIdValue: `PeerId.toInt64()` of the dialog.
    ///   - store: the account's `HiddenChatStore`.
    ///   - passcodeManager: gates the write while the list is locked.
    public static func menuAction(forPeerIdValue peerIdValue: Int64,
                                  store: HiddenChatStore,
                                  accountPeerIdValue: Int64? = nil,
                                  passcodeManager: HiddenChatPasscodeManager = .shared) -> HiddenChatHideMenuAction {
        // isHidden reads the filter index, so the title is correct even
        // while the passcode session is locked (audit 08-F11).
        let isHidden = store.isHidden(peerIdValue: peerIdValue)
        return HiddenChatHideMenuAction(
            title: isHidden ? "Unhide chat" : "Hide chat",
            hides: !isHidden,
            perform: { presenter in
                Self.performHide(!isHidden, peerIdValue: peerIdValue, store: store,
                                accountPeerIdValue: accountPeerIdValue,
                                passcodeManager: passcodeManager, presenter: presenter)
            }
        )
    }

    /// Hide/unhide one dialog.
    /// - Saved Messages (`accountPeerIdValue`) can never be hidden.
    /// - Hiding with NO passcode set requires setting one first
    ///   (audit 08-F4: pre-passcode hiding was revealable by anyone
    ///   choosing their own PIN). Unhiding never requires setup.
    /// - With a passcode set but session locked, prompt first.
    /// - Completion reports the ACTUAL resulting state (08-F11).
    public static func performHide(_ hide: Bool,
                                   peerIdValue: Int64,
                                   store: HiddenChatStore,
                                   accountPeerIdValue: Int64? = nil,
                                   passcodeManager: HiddenChatPasscodeManager = .shared,
                                   presenter: UIViewController,
                                   completion: ((Bool) -> Void)? = nil) {
        if hide, let accountPeerIdValue, peerIdValue == accountPeerIdValue {
            completion?(false)
            return
        }
        let apply: () -> Void = {
            _ = store.setHidden(hide, peerIdValue: peerIdValue)
            completion?(store.isHidden(peerIdValue: peerIdValue) == hide)
        }
        if hide, !passcodeManager.hasPasscode {
            let setup = HiddenChatPasscodeSetupViewController(manager: passcodeManager, mode: .setup, store: store) { result in
                if result == .done {
                    apply()
                } else {
                    completion?(false)
                }
            }
            sgPresentInWindowHierarchy(setup, from: presenter) {
                completion?(false)
            }
            return
        }
        guard passcodeManager.hasPasscode, !passcodeManager.isSessionUnlocked else {
            apply()
            return
        }
        let prompt = HiddenChatPasscodePromptViewController(manager: passcodeManager) { result in
            guard result == .authenticated else {
                completion?(false)
                return
            }
            apply()
        }
        sgPresentInWindowHierarchy(prompt, from: presenter) {
            completion?(false)
        }
    }

    /// Unhide without a prompt (used by the hidden list's own swipe
    /// action — the user already authenticated to see the list). Returns
    /// false and writes nothing when the store's cryptor is locked (the
    /// session re-locked after the list opened); callers that must succeed
    /// should use `performHide(_:peerIdValue:store:passcodeManager:presenter:completion:)`,
    /// which prompts first.
    @discardableResult
    public static func unhide(peerIdValue: Int64, store: HiddenChatStore) -> Bool {
        return store.setHidden(false, peerIdValue: peerIdValue)
    }
}

// MARK: - Hidden-chats list screen

/// The passcode-gated hidden-chats list. This is the **only** screen that
/// uses `HiddenChatFilter.VisibilityContext.hiddenList` — every other list
/// filters hidden dialogs out (Worker 8, `HiddenChatFilter`).
///
/// Behaviour:
/// * Rows come from `HiddenChatStore.hiddenPeerIds()` and refresh on
///   `HiddenChatStore.didChangeNotification`.
/// * Tapping a row opens the chat through `HiddenChatLockGate` first: a
///   hidden chat can also be locked (H7), and the lock still applies.
/// * Swipe-to-unhide removes the chat from the list (it reappears in the
///   main list; no message data is touched).
/// * The navigation-bar Passcode button opens change / remove flows.
public final class HiddenChatListViewController: UITableViewController {

    private let store: HiddenChatStore
    private let passcodeManager: HiddenChatPasscodeManager
    private let lockManager: HiddenChatLockManager
    private weak var dataSource: HiddenChatListDataSource?
    private var peerIds: [Int64] = []

    public init(store: HiddenChatStore,
                passcodeManager: HiddenChatPasscodeManager = .shared,
                lockManager: HiddenChatLockManager = .shared,
                dataSource: HiddenChatListDataSource) {
        self.store = store
        self.passcodeManager = passcodeManager
        self.lockManager = lockManager
        self.dataSource = dataSource
        super.init(style: .plain)
        self.title = "Hidden Chats"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override public func viewDidLoad() {
        super.viewDidLoad()
        self.tableView.register(UITableViewCell.self, forCellReuseIdentifier: "HiddenChatCell")
        self.navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: "Passcode", style: .plain, target: self, action: #selector(self.passcodeButtonPressed)
        )
        self.navigationItem.leftBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .done, target: self, action: #selector(self.donePressed)
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(self.storeDidChange),
            name: HiddenChatStore.didChangeNotification, object: nil
        )
        self.reload()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func storeDidChange() {
        self.reload()
    }

    private func reload() {
        self.peerIds = self.store.hiddenPeerIds()
        self.tableView.reloadData()
    }

    @objc private func donePressed() {
        self.dismiss(animated: true)
    }

    @objc private func passcodeButtonPressed() {
        let alert = UIAlertController(title: "Hidden-Chats Passcode", message: nil, preferredStyle: .actionSheet)
        alert.addAction(UIAlertAction(title: "Change Passcode", style: .default, handler: { [weak self] _ in
            guard let self else {
                return
            }
            let setup = HiddenChatPasscodeSetupViewController(manager: self.passcodeManager, mode: .change, store: self.store) { _ in }
            sgPresentInWindowHierarchy(setup, from: self)
        }))
        alert.addAction(UIAlertAction(title: "Remove Passcode", style: .destructive, handler: { [weak self] _ in
            guard let self else {
                return
            }
            self.offerRemovePasscode()
        }))
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        sgPresentInWindowHierarchy(alert, from: self)
    }

    private func offerRemovePasscode() {
        let alert = UIAlertController(
            title: "Remove Passcode?",
            message: "Hidden chats will no longer need a passcode. They stay hidden until you unhide them.",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "Remove", style: .destructive, handler: { [weak self] _ in
            guard let self else {
                return
            }
            // Removal requires the current code; the prompt is the gate.
            // On success the manager acts on the fresh authentication
            // (`removePasscodeAfterAuthentication`) — the code value is
            // never passed around or retained by this screen.
            let prompt = HiddenChatPasscodePromptViewController(manager: self.passcodeManager) { [weak self] result in
                guard let self, result == .authenticated else {
                    return
                }
                do {
                    try self.passcodeManager.removePasscodeAfterAuthentication(store: self.store)
                } catch {
                    let note = UIAlertController(title: "Could Not Remove", message: "The passcode session expired. Try again.", preferredStyle: .alert)
                    note.addAction(UIAlertAction(title: "OK", style: .default))
                    sgPresentInWindowHierarchy(note, from: self)
                }
            }
            sgPresentInWindowHierarchy(prompt, from: self)
        }))
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        sgPresentInWindowHierarchy(alert, from: self)
    }

    // MARK: - Table

    override public func numberOfSections(in tableView: UITableView) -> Int {
        return 1
    }

    override public func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        return max(self.peerIds.count, 1)
    }

    override public func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "HiddenChatCell", for: indexPath)
        if self.peerIds.isEmpty {
            cell.textLabel?.text = "No hidden chats"
            cell.textLabel?.textColor = .secondaryLabel
            cell.accessoryType = .none
            cell.selectionStyle = .none
        } else {
            let peerIdValue = self.peerIds[indexPath.row]
            cell.textLabel?.text = self.dataSource?.displayName(forPeerIdValue: peerIdValue) ?? "Hidden chat"
            cell.textLabel?.textColor = .label
            cell.accessoryType = .disclosureIndicator
            cell.selectionStyle = .default
        }
        return cell
    }

    override public func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard !self.peerIds.isEmpty else {
            return
        }
        let peerIdValue = self.peerIds[indexPath.row]
        // A hidden chat may also be locked (H7): the lock gate applies
        // even here, inside the already-authenticated hidden list.
        // (R3 fix: the call previously omitted the required `accountId:`
        // argument — it did not compile.)
        HiddenChatLockGate.gateOpen(
            peerIdValue: peerIdValue,
            accountId: self.store.accountId,
            passcodeManager: self.passcodeManager,
            lockManager: self.lockManager,
            presenter: self
        ) { [weak self] in
            guard let self else {
                return
            }
            self.dataSource?.openChat(peerIdValue: peerIdValue, from: self)
        }
    }

    override public func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard !self.peerIds.isEmpty else {
            return nil
        }
        let peerIdValue = self.peerIds[indexPath.row]
        // Unhide through performHide, not the direct store write: if the
        // session re-locked while this list was open (e.g. app background),
        // the store refuses a locked write (R3 fix in HiddenChatStore), so
        // the user is prompted for the passcode instead of the swipe
        // silently doing nothing.
        let unhide = UIContextualAction(style: .normal, title: "Unhide") { [weak self] _, _, completion in
            guard let self else {
                completion(false)
                return
            }
            HiddenChatHideActions.performHide(false, peerIdValue: peerIdValue, store: self.store, passcodeManager: self.passcodeManager, presenter: self) { success in
                completion(success)
            }
        }
        unhide.backgroundColor = .systemBlue
        return UISwipeActionsConfiguration(actions: [unhide])
    }
}
