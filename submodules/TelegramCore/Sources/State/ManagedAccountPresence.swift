import Foundation
internal import TelegramApi
import Postbox
import SwiftSignalKit
import MtProtoKit
import SGSimpleSettings

private typealias SignalKitTimer = SwiftSignalKit.Timer


private final class AccountPresenceManagerImpl {
    private let queue: Queue
    private let network: Network
    let isPerformingUpdate = ValuePromise<Bool>(false, ignoreRepeated: true)
    
    private var shouldKeepOnlinePresenceDisposable: Disposable?
    private let currentRequestDisposable = MetaDisposable()
    private var onlineTimer: SignalKitTimer?
    private var ghostOfflineTimer: SignalKitTimer?
    private var offlineRetryTimer: SignalKitTimer?
    private var ghostDefaultsObserver: NSObjectProtocol?
    
    /// Last effective presence value applied; `nil` until the first
    /// producer emission (audit 04 BUG-1: initial `false` previously
    /// matched a hard-coded `wasOnline = false`, so offline was never
    /// actively asserted on launch / account switch with ghost on).
    private var wasOnline: Bool?
    
    init(queue: Queue, shouldKeepOnlinePresence: Signal<Bool, NoError>, network: Network) {
        self.queue = queue
        self.network = network
        
        self.shouldKeepOnlinePresenceDisposable = (shouldKeepOnlinePresence
        |> distinctUntilChanged
        |> deliverOn(self.queue)).start(next: { [weak self] value in
            guard let `self` = self else {
                return
            }
            self.applyRequestedPresence(value)
        })
        
        // Ghost hide-online flips (including backup restore) may not
        // produce a producer emission — e.g. the gated value stays
        // `false` — so re-evaluate on defaults changes too.
        self.ghostDefaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let `self` = self else {
                return
            }
            self.queue.async {
                self.reevaluateGhostOffline()
            }
        }
    }
    
    deinit {
        assert(self.queue.isCurrent())
        self.shouldKeepOnlinePresenceDisposable?.dispose()
        self.currentRequestDisposable.dispose()
        self.onlineTimer?.invalidate()
        self.ghostOfflineTimer?.invalidate()
        self.offlineRetryTimer?.invalidate()
        if let ghostDefaultsObserver = self.ghostDefaultsObserver {
            NotificationCenter.default.removeObserver(ghostDefaultsObserver)
        }
    }
    
    private var isHideOnlineActive: Bool {
        // Live/uncached app-group read (audit 17-B1); also the RPC-level
        // defence-in-depth gate (audit 04 RISK-1): even if a future
        // producer sets `true` ungated, no online ping leaves here.
        return SGSimpleSettings.liveIsGhostHideOnlineActive
    }
    
    private func applyRequestedPresence(_ requested: Bool) {
        let value = requested && !self.isHideOnlineActive
        if self.wasOnline != value {
            // First emission: assert offline actively only under ghost.
            // Stock initial-`false` (incl. the notification-service
            // standalone account) must not send offline:true and fight a
            // main app that is legitimately online.
            if self.wasOnline == nil && !value && !self.isHideOnlineActive {
                self.wasOnline = value
            } else {
                self.wasOnline = value
                self.updatePresence(value)
            }
        }
        self.reevaluateGhostOffline()
    }
    
    /// While hide-online is active and presence is offline, re-assert
    /// `offline: true` periodically (audit 04 BUG-1): sending a message
    /// or other server activity re-exposes the account, and with the
    /// producer value pinned at `false` nothing else would ever re-hide
    /// it. Bounds post-send exposure to one interval. Stops as soon as
    /// hide-online turns off or presence goes online.
    private func reevaluateGhostOffline() {
        // Ghost turned on (or restored) while we believe we are online
        // and no producer emission arrived: force offline now.
        if self.isHideOnlineActive && self.wasOnline == true {
            self.wasOnline = false
            self.updatePresence(false)
        }
        if self.isHideOnlineActive && self.wasOnline == false {
            if self.ghostOfflineTimer == nil {
                let timer = SignalKitTimer(timeout: 45.0, repeat: true, completion: { [weak self] in
                    guard let strongSelf = self else {
                        return
                    }
                    if strongSelf.isHideOnlineActive && strongSelf.wasOnline == false {
                        strongSelf.updatePresence(false)
                    } else {
                        strongSelf.ghostOfflineTimer?.invalidate()
                        strongSelf.ghostOfflineTimer = nil
                    }
                }, queue: self.queue)
                self.ghostOfflineTimer = timer
                timer.start()
            }
        } else {
            self.ghostOfflineTimer?.invalidate()
            self.ghostOfflineTimer = nil
        }
    }
    
    private func updatePresence(_ isOnline: Bool) {
        // RPC-level gate (04 RISK-1): never emit online while ghost
        // hide-online is active, whoever asked.
        let isOnline = isOnline && !self.isHideOnlineActive
        let request: Signal<Api.Bool, MTRpcError>
        if isOnline {
            self.offlineRetryTimer?.invalidate()
            self.offlineRetryTimer = nil
            let timer = SignalKitTimer(timeout: 30.0, repeat: false, completion: { [weak self] in
                guard let strongSelf = self else {
                    return
                }
                strongSelf.updatePresence(true)
            }, queue: self.queue)
            self.onlineTimer = timer
            timer.start()
            request = self.network.request(Api.functions.account.updateStatus(offline: .boolFalse))
        } else {
            self.onlineTimer?.invalidate()
            self.onlineTimer = nil
            request = self.network.request(Api.functions.account.updateStatus(offline: .boolTrue))
        }
        self.isPerformingUpdate.set(true)
        self.currentRequestDisposable.set((request
        |> deliverOn(self.queue)).start(error: { [weak self] _ in
            guard let strongSelf = self else {
                return
            }
            strongSelf.isPerformingUpdate.set(false)
            // Audit 04 BUG-2: a failed offline request was swallowed and
            // de-duplication prevented any re-send, leaving the account
            // server-online indefinitely. Retry until success or until
            // presence goes online. (The online direction already
            // self-heals via its 30 s re-ping timer.)
            if !isOnline && strongSelf.wasOnline == false {
                strongSelf.offlineRetryTimer?.invalidate()
                let timer = SignalKitTimer(timeout: 30.0, repeat: false, completion: { [weak self] in
                    guard let strongSelf = self else {
                        return
                    }
                    strongSelf.offlineRetryTimer = nil
                    if strongSelf.wasOnline == false {
                        strongSelf.updatePresence(false)
                    }
                }, queue: strongSelf.queue)
                strongSelf.offlineRetryTimer = timer
                timer.start()
            }
        }, completed: { [weak self] in
            guard let strongSelf = self else {
                return
            }
            strongSelf.isPerformingUpdate.set(false)
            if !isOnline {
                strongSelf.offlineRetryTimer?.invalidate()
                strongSelf.offlineRetryTimer = nil
            }
        }))
    }
}

final class AccountPresenceManager {
    private let queue = Queue()
    private let impl: QueueLocalObject<AccountPresenceManagerImpl>
    
    init(shouldKeepOnlinePresence: Signal<Bool, NoError>, network: Network) {
        let queue = self.queue
        self.impl = QueueLocalObject(queue: self.queue, generate: {
            return AccountPresenceManagerImpl(queue: queue, shouldKeepOnlinePresence: shouldKeepOnlinePresence, network: network)
        })
    }
    
    func isPerformingUpdate() -> Signal<Bool, NoError> {
        return Signal { subscriber in
            let disposable = MetaDisposable()
            self.impl.with { impl in
                disposable.set(impl.isPerformingUpdate.get().start(next: { value in
                    subscriber.putNext(value)
                }))
            }
            return disposable
        }
    }
}
