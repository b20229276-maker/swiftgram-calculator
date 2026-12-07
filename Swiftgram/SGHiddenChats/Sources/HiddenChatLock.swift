import Foundation
import UIKit
import SGAppGroupIdentifier

// MARK: - Per-chat lock (Android §3.2 H7; Worker 9)
//
// ==========================================================================
// LOCK vs HIDE — THE DISTINCTION (read before touching either)
// ==========================================================================
// Android evidence: ARSC `0x7f102b05/06` "Lock chat(s)", dex
// `TurboLockChats` / `TurboLockChat` / `TurboUnlockChat` / `TurboChatLocked`.
//
// * HIDDEN chat (H1, Worker 8's `HiddenChatStore`): REMOVED from the main
//   list. Invisible. Reachable only through the passcode-gated hidden list
//   (reveal gesture — see `HiddenChatReveal.swift`).
// * LOCKED chat (H7, this file): STAYS VISIBLE in the main list, with its
//   normal unread badge and preview. Opening it requires the hidden-chats
//   passcode. The lock gates *entry*, not *visibility*.
//
// A chat can be both hidden and locked: it is then invisible in the main
// list, and opening it from the hidden list still requires the passcode
// (the hidden list's row tap runs the lock gate too).
//
// The lock uses the SAME passcode as hidden chats (one credential, owned by
// `HiddenChatPasscodeManager`) — Android has one Turbo lock credential for
// both, and a second PIN would be a new design, not a port.
// ==========================================================================
//
// Storage: the locked set is per-account, in the app-group `UserDefaults`
// (same pattern as Worker 8's `HiddenChatStore`: `sgLockedChats.<accountId>`
// → JSON `[Int64]` of `PeerId.toInt64()` values). The lock flag is a
// *local UI gate*, not message data: locking never hides, deletes, or
// re-encrypts anything. The locked set itself is NOT encrypted under the
// passcode — knowing *which* chats are locked reveals nothing about their
// content, and the gate (passcode on open) is enforced in code, not by
// the storage format. (Contrast: the *hidden* set is encrypted, because
// its mere membership is the secret.)
//
// Session unlock: after the passcode is entered for a locked chat, that
// chat stays openable for `sessionUnlockDuration` (5 min) without
// re-prompting, so reading a locked chat is not a prompt-per-message
// ordeal. The unlock lives in memory only and is dropped by `lockAllSessions`
// (call on app background) or when the duration expires.

/// Per-account store + in-memory session unlocks for locked chats.
public final class HiddenChatLockManager: @unchecked Sendable {

    public static let shared = HiddenChatLockManager()

    /// How long one successful passcode entry keeps a locked chat openable.
    public static let sessionUnlockDuration: TimeInterval = 300 // 5 minutes

    private let userDefaults: UserDefaults
    private let lock = NSLock()
    /// peerIdValue → unlock expiry (unix time). Memory only.
    private var sessionUnlocks: [Int64: TimeInterval] = [:]

    public init(userDefaults: UserDefaults? = nil) {
        self.userDefaults = userDefaults ?? UserDefaults(suiteName: sgAppGroupIdentifier()) ?? .standard
    }

    public static func key(forAccountId accountId: Int64) -> String {
        return "sgLockedChats.\(accountId)"
    }

    // MARK: - Lock flag

    /// Locked peer-id values for this account, sorted for stable display.
    public func lockedPeerIds(accountId: Int64) -> [Int64] {
        return Array(lockedSet(accountId: accountId)).sorted()
    }

    /// True when the dialog is locked (stays visible; passcode to open).
    public func isLocked(peerIdValue: Int64, accountId: Int64) -> Bool {
        return lockedSet(accountId: accountId).contains(peerIdValue)
    }

    /// Lock or unlock a dialog. Returns true when the set changed.
    @discardableResult
    public func setLocked(_ locked: Bool, peerIdValue: Int64, accountId: Int64) -> Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        var set = self.readLocked(accountId: accountId)
        let changed: Bool
        if locked {
            changed = set.insert(peerIdValue).inserted
        } else {
            changed = set.remove(peerIdValue) != nil
            // Unlocking the flag also drops any session unlock for it.
            self.sessionUnlocks.removeValue(forKey: peerIdValue)
        }
        if changed {
            self.writeLocked(set, accountId: accountId)
        }
        return changed
    }

    // MARK: - Session unlocks

    /// True when the passcode was entered for this chat within
    /// `sessionUnlockDuration` and it has not been re-locked since.
    public func isUnlockedInSession(peerIdValue: Int64) -> Bool {
        self.lock.lock()
        defer { self.lock.unlock() }
        guard let expiry = self.sessionUnlocks[peerIdValue] else {
            return false
        }
        if expiry < Date().timeIntervalSince1970 {
            self.sessionUnlocks.removeValue(forKey: peerIdValue)
            return false
        }
        return true
    }

    /// Record a successful passcode entry for this chat.
    public func markUnlockedInSession(peerIdValue: Int64) {
        self.lock.lock()
        defer { self.lock.unlock() }
        self.sessionUnlocks[peerIdValue] = Date().timeIntervalSince1970 + Self.sessionUnlockDuration
    }

    /// Drop all in-memory unlocks (app background, explicit "lock now").
    /// The lock *flags* are untouched — only the session grace ends.
    public func lockAllSessions() {
        self.lock.lock()
        defer { self.lock.unlock() }
        self.sessionUnlocks.removeAll()
    }

    // MARK: - Private storage

    private func lockedSet(accountId: Int64) -> Set<Int64> {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.readLocked(accountId: accountId)
    }

    private func readLocked(accountId: Int64) -> Set<Int64> {
        guard let data = self.userDefaults.data(forKey: Self.key(forAccountId: accountId)),
              let ids = try? JSONDecoder().decode([Int64].self, from: data) else {
            return []
        }
        return Set(ids)
    }

    private func writeLocked(_ set: Set<Int64>, accountId: Int64) {
        guard let data = try? JSONEncoder().encode(Array(set)) else {
            return
        }
        self.userDefaults.set(data, forKey: Self.key(forAccountId: accountId))
    }
}

// MARK: - Open gate

/// The single choke point for opening a locked chat. Every chat-open path
/// for a locked dialog must go through `gateOpen` (see patch
/// `w9-ChatListLockGate.patch.txt`); opening a chat any other way bypasses
/// the lock.
///
/// Flow:
/// 1. Not locked, or unlocked in session → `proceed()` immediately.
/// 2. No passcode set yet → offer to set one (a locked chat with no
///    passcode is a configuration error state — it cannot be opened until
///    a passcode exists); on setup success, unlock + proceed.
/// 3. Passcode set → prompt; on success, mark the session unlocked and
///    proceed. On cancel, nothing happens (the chat simply does not open).
public enum HiddenChatLockGate {

    public static func gateOpen(peerIdValue: Int64,
                               accountId: Int64,
                               passcodeManager: HiddenChatPasscodeManager = .shared,
                               lockManager: HiddenChatLockManager = .shared,
                               presenter: UIViewController,
                               proceed: @escaping () -> Void) {
        guard lockManager.isLocked(peerIdValue: peerIdValue, accountId: accountId),
              !lockManager.isUnlockedInSession(peerIdValue: peerIdValue) else {
            proceed()
            return
        }
        if !passcodeManager.hasPasscode {
            let alert = UIAlertController(
                title: "Locked Chat",
                message: "This chat is locked, but no hidden-chats passcode is set yet. Set one to open it.",
                preferredStyle: .alert
            )
            alert.addAction(UIAlertAction(title: "Set Passcode", style: .default, handler: { _ in
                let setup = HiddenChatPasscodeSetupViewController(manager: passcodeManager, mode: .setup) { result in
                    if result == .done {
                        lockManager.markUnlockedInSession(peerIdValue: peerIdValue)
                        proceed()
                    }
                }
                presenter.present(setup, animated: true)
            }))
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
            presenter.present(alert, animated: true)
            return
        }
        let prompt = HiddenChatPasscodePromptViewController(manager: passcodeManager) { result in
            guard result == .authenticated else {
                return
            }
            lockManager.markUnlockedInSession(peerIdValue: peerIdValue)
            proceed()
        }
        presenter.present(prompt, animated: true)
    }
}

// MARK: - Lock / unlock context-menu action (H7)

/// One lock/unlock row for the chat context menu. The patch
/// `w9-ChatContextMenus.patch.txt` converts this into a real
/// `ContextMenuItem` inside `chatContextMenuItems(...)`
/// (`submodules/ChatListUI/Sources/ChatContextMenus.swift:83`).
/// Locking a chat is free (no prompt); *unlocking the flag* from the menu
/// requires the passcode, so a bystander cannot remove the lock.
public struct HiddenChatLockMenuAction {
    /// "Lock chat" / "Unlock chat" (ARSC `0x7f102b05/06`).
    public let title: String
    /// True when tapping locks; false when tapping unlocks the flag.
    public let locks: Bool
    public let perform: (_ presenter: UIViewController) -> Void
}

public enum HiddenChatLockActions {

    public static func menuAction(forPeerIdValue peerIdValue: Int64,
                                  accountId: Int64,
                                  lockManager: HiddenChatLockManager = .shared,
                                  passcodeManager: HiddenChatPasscodeManager = .shared) -> HiddenChatLockMenuAction {
        let isLocked = lockManager.isLocked(peerIdValue: peerIdValue, accountId: accountId)
        return HiddenChatLockMenuAction(
            title: isLocked ? "Unlock chat" : "Lock chat",
            locks: !isLocked,
            perform: { presenter in
                if isLocked {
                    // Removing the lock needs the passcode.
                    let prompt = HiddenChatPasscodePromptViewController(manager: passcodeManager) { result in
                        guard result == .authenticated else {
                            return
                        }
                        _ = lockManager.setLocked(false, peerIdValue: peerIdValue, accountId: accountId)
                    }
                    presenter.present(prompt, animated: true)
                } else {
                    _ = lockManager.setLocked(true, peerIdValue: peerIdValue, accountId: accountId)
                }
            }
        )
    }
}
