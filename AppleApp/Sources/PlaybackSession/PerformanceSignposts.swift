import Foundation
import os

/// DEBUG-only os_signpost intervals for performance investigation (audio
/// benchmark workstream). Everything here compiles to a no-op in release
/// builds; in DEBUG the intervals appear in Instruments' os_signpost
/// instrument under the "Performance" category.
///
/// Intervals are keyed rather than id-passed: `begin(_:key:)` stores the
/// signpost id under the key and `end(_:key:)` closes it, so a begin and its
/// end can live in different functions (a load starts in `loadCurrent` and
/// finishes in `loadDidSucceed`) without threading an id through shared
/// controller state. Keys should identify the work item (entry id, source
/// path, analysis key).
enum PerformanceSignposts {
    #if DEBUG
    private static let log = OSLog(
        subsystem: Bundle.main.bundleIdentifier ?? "com.bitchord.app",
        category: "Performance"
    )

    /// Lock-protected id registry; static mutable state would otherwise trip
    /// Swift concurrency checking.
    private final class Registry: @unchecked Sendable {
        static let shared = Registry()
        private let lock = NSLock()
        private var ids: [String: OSSignpostID] = [:]

        func store(_ id: OSSignpostID, forKey key: String) {
            lock.lock()
            ids[key] = id
            lock.unlock()
        }

        func take(_ key: String) -> OSSignpostID? {
            lock.lock()
            defer { lock.unlock() }
            return ids.removeValue(forKey: key)
        }
    }

    private static func registryKey(_ name: StaticString, _ key: String) -> String {
        "\(name)/\(key)"
    }

    static func begin(_ name: StaticString, key: String) {
        let id = OSSignpostID(log: log)
        os_signpost(.begin, log: log, name: name, signpostID: id, "%{public}@", key as NSString)
        Registry.shared.store(id, forKey: registryKey(name, key))
    }

    static func end(_ name: StaticString, key: String) {
        guard let id = Registry.shared.take(registryKey(name, key)) else { return }
        os_signpost(.end, log: log, name: name, signpostID: id, "%{public}@", key as NSString)
    }

    static func event(_ name: StaticString, key: String) {
        os_signpost(.event, log: log, name: name, "%{public}@", key as NSString)
    }
    #else
    static func begin(_ name: StaticString, key: String) {}
    static func end(_ name: StaticString, key: String) {}
    static func event(_ name: StaticString, key: String) {}
    #endif
}
