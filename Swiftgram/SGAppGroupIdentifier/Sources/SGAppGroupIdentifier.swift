import Foundation

public let FALLBACK_BASE_BUNDLE_ID: String = "app.swiftgram.ios"

public func sgBaseBundleIdentifier() -> String {
    let baseBundleId: String
    if let bundleId: String = Bundle.main.bundleIdentifier {
        if Bundle.main.bundlePath.hasSuffix(".appex") {
            if let lastDotRange: Range<String.Index> = bundleId.range(of: ".", options: [.backwards]) {
                baseBundleId = String(bundleId[..<lastDotRange.lowerBound])
            } else {
                baseBundleId = FALLBACK_BASE_BUNDLE_ID
            }
        } else {
            baseBundleId = bundleId
        }
    } else {
        baseBundleId = FALLBACK_BASE_BUNDLE_ID
    }
    return baseBundleId
}

public func sgAppGroupIdentifier() -> String {
    let result: String = "group.\(sgBaseBundleIdentifier())"
    
    #if DEBUG
    print("APP_GROUP_IDENTIFIER: \(result)")
    #endif
    
    return result
}

// MARK: - App-group availability, fallback container, detectable suite fallback
//
// Signing reality for this build (audit thread-20 §2): a shared/free
// certificate may not grant `com.apple.security.application-groups`, in which
// case `containerURL(forSecurityApplicationGroupIdentifier:)` returns nil and
// the stock launch path dead-ends at an "Error 2" alert. The helpers below
// make that state (a) detectable instead of silent (thread-17 R2) and
// (b) survivable for the main app via a dedicated sandbox fallback container,
// without changing the normal entitled path in any way.

private let sgAppGroupUnavailableLogOnce: Void = {
    NSLog("[SG.AppGroup] WARNING: app-group container/suite '%@' is unavailable in this process (bundle %@). The signed app was probably not granted the com.apple.security.application-groups entitlement. Extension data sharing is OFF; main-app data uses the sandbox fallback container and UserDefaults.standard.", sgAppGroupIdentifier(), Bundle.main.bundleIdentifier ?? "unknown")
}()

/// True when this process can actually reach the app-group container.
/// Logs loudly (once per process) when it cannot, so a missing entitlement
/// is never a silent fail-open for ghost/hidden filtering.
public func sgAppGroupContainerIsAvailable() -> Bool {
    let available = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: sgAppGroupIdentifier()) != nil
    if !available {
        _ = sgAppGroupUnavailableLogOnce
    }
    return available
}

/// The app-group `UserDefaults` suite, or `.standard` when the group
/// container is unreachable. Unlike a bare `?? .standard`, the fallback is logged once per
/// process so it is detectable in device logs. Callers that must fail closed
/// (hidden/ghost filtering in an extension) should check
/// `sgAppGroupContainerIsAvailable()` first instead of trusting `.standard`.
public func sgAppGroupUserDefaults() -> UserDefaults {
    // Calculator build (deep-03 M3): UserDefaults(suiteName:) returns a
    // non-nil object even without the app-group entitlement, so a bare
    // `?? .standard` (or a nil check here) never falls back -- reads and
    // writes go to a suite that is not shared and may not persist. The
    // container lookup is the actual entitlement test: only use the
    // suite when the group container is reachable, otherwise use
    // .standard (main-app sandbox, persists across launches and
    // over-installs) and log loudly once. Note the split-brain caveat:
    // values written to .standard while unentitled are not migrated into
    // the suite if a later signing grants the group.
    if sgAppGroupContainerIsAvailable(), let suite = UserDefaults(suiteName: sgAppGroupIdentifier()) {
        return suite
    }
    _ = sgAppGroupUnavailableLogOnce
    return .standard
}

/// Dedicated sandbox directory used as a stand-in app-group container by the
/// MAIN APP ONLY when the app-group entitlement is missing. It is a private
/// sub-directory (never Application Support itself) because
/// `performAppGroupUpgrades` deletes every top-level directory in the
/// container except `telegram-data` and `Library`.
private func sgFallbackContainerURL() -> URL? {
    guard let applicationSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
        return nil
    }
    let fallback = applicationSupport.appendingPathComponent("SGAppGroupFallback", isDirectory: true)
    do {
        try FileManager.default.createDirectory(at: fallback, withIntermediateDirectories: true, attributes: nil)
    } catch {
        NSLog("[SG.AppGroup] ERROR: could not create fallback container %@: %@", fallback.path, String(describing: error))
        return nil
    }
    return fallback
}

/// If data was created in the sandbox fallback (a previous install signed
/// without the app-group entitlement) and the real group container has since
/// become available and is still empty, move the fallback data into the
/// group container so the account does not appear to vanish. Each top-level
/// item (`telegram-data`, `Library`) is a single rename on the same volume.
/// If BOTH containers already hold `telegram-data`, nothing is merged or
/// deleted: the group container wins and the fallback copy is left intact
/// (recoverable by signing without the group again) with a loud log line.
private func sgMigrateFallbackContainerIfNeeded(groupURL: URL) {
    guard !Bundle.main.bundlePath.hasSuffix(".appex"),
          let fallback = sgFallbackContainerURL() else {
        return
    }
    let fileManager = FileManager.default
    let fallbackData = fallback.appendingPathComponent("telegram-data", isDirectory: true)
    let groupData = groupURL.appendingPathComponent("telegram-data", isDirectory: true)
    guard fileManager.fileExists(atPath: fallbackData.path) else {
        return
    }
    guard !fileManager.fileExists(atPath: groupData.path) else {
        NSLog("[SG.AppGroup] WARNING: both the app-group container and the sandbox fallback hold telegram-data. Using the app-group container; fallback data at %@ was left untouched (not merged, not deleted).", fallback.path)
        return
    }
    for item in ["telegram-data", "Library"] {
        let source = fallback.appendingPathComponent(item, isDirectory: true)
        let destination = groupURL.appendingPathComponent(item, isDirectory: true)
        guard fileManager.fileExists(atPath: source.path),
              !fileManager.fileExists(atPath: destination.path) else {
            continue
        }
        do {
            try fileManager.moveItem(at: source, to: destination)
            NSLog("[SG.AppGroup] Migrated fallback %@ into the app-group container.", item)
        } catch {
            NSLog("[SG.AppGroup] ERROR: could not migrate fallback %@ into the app-group container: %@. Fallback data left in place.", item, String(describing: error))
        }
    }
}

/// The container the data root should be built from:
/// - entitled process: the real app-group container (unchanged stock path,
///   plus one-time fallback migration above);
/// - main app without the entitlement: the sandbox fallback container, so
///   the app launches (calculator gate, login, chats) instead of
///   dead-ending at "Error 2"; only extension sharing is lost;
/// - extension without the entitlement: nil. Extensions must NOT fall back
///   to their own sandbox, which would create a divergent empty database.
public func sgAppGroupContainerURL() -> URL? {
    if let groupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: sgAppGroupIdentifier()) {
        sgMigrateFallbackContainerIfNeeded(groupURL: groupURL)
        return groupURL
    }
    _ = sgAppGroupUnavailableLogOnce
    if Bundle.main.bundlePath.hasSuffix(".appex") {
        return nil
    }
    return sgFallbackContainerURL()
}
