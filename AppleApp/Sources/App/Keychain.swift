import Foundation
import Security

/// The four Security operations the local credential store needs.
///
/// Production uses [SecurityKeychainBackend]; the verification harness
/// substitutes an in-memory implementation so it can inspect the exact query and
/// mutation sequence without touching a real login keychain.
protocol KeychainBackend {
    func copyMatching(_ query: [String: Any]) -> (status: OSStatus, result: AnyObject?)
    func update(_ query: [String: Any], _ attributes: [String: Any]) -> OSStatus
    func add(_ query: [String: Any]) -> OSStatus
    func delete(_ query: [String: Any]) -> OSStatus
}

struct SecurityKeychainBackend: KeychainBackend {
    func copyMatching(_ query: [String: Any]) -> (status: OSStatus, result: AnyObject?) {
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return (status, result)
    }

    func update(_ query: [String: Any], _ attributes: [String: Any]) -> OSStatus {
        SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    }

    func add(_ query: [String: Any]) -> OSStatus {
        SecItemAdd(query as CFDictionary, nil)
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        SecItemDelete(query as CFDictionary)
    }
}

/// One Keychain accessor, shared by the YouTube session cookie and every other
/// credential the app holds.
///
/// The port previously had [AuthStore] for the cookie and nothing for the rest,
/// so `discord_token` sat in `NSUserDefaults` — plain text, included in backups,
/// and readable by anything with access to the container. Upstream keeps the
/// Discord token, the YouTube cookie, and the WebDAV and SMB passwords together
/// in `EncryptedSharedPreferences` and excludes them from its backup export; this
/// is the same policy on the platform's equivalent facility.
///
/// Accessibility is `AfterFirstUnlockThisDeviceOnly` rather than the
/// generic-password default of `WhenUnlocked`, so a credential is still readable
/// to the background playback path on a device that has been locked since boot.
/// The `ThisDeviceOnly` half keeps it out of iCloud Keychain and out of any
/// backup that would restore it to a different device.
enum Keychain {
    private static let namespace: String = {
        #if DEBUG
        // The muted CLI diagnostic has its own container and credentials.
        if let identifier = Bundle.main.bundleIdentifier,
           identifier.hasPrefix("app.bitchord.BitChord.queuevalidation") {
            return identifier
        }
        #endif
        return "app.bitchord.BitChord"
    }()
    private static let service = namespace + ".credentials"
    private static let synchronizableService = namespace
    private static let local = KeychainCredentialStore(
        service: service,
        backend: SecurityKeychainBackend()
    )

    /// Read a value, or nil when there is none.
    ///
    /// Any failure — a locked Keychain, a malformed item, an OSStatus this code
    /// does not recognise — answers nil rather than throwing, so a credential
    /// that cannot be read degrades to "not signed in" instead of taking the app
    /// down on launch.
    static func get(_ account: String) -> String? {
        local.get(account)
    }

    /// A failed read and a missing item require different persistence decisions.
    static func read(_ account: String) -> (value: String?, available: Bool) {
        local.read(account)
    }

    @discardableResult
    static func put(_ account: String, _ value: String?) -> Bool {
        local.put(account, value)
    }

    @discardableResult
    static func clear(_ account: String) -> Bool {
        local.clear(account)
    }

    /// Read the iCloud-synchronizable session item. It has a separate service
    /// and accessibility class from the local playback cookie.
    static func getSynchronizable(_ account: String) -> String? {
        var query = synchronizableQuery(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Upsert a synchronizable item using an accessibility class supported by
    /// iCloud Keychain. Errors intentionally carry no credential data.
    @discardableResult
    static func putSynchronizable(_ account: String, _ value: String) -> Bool {
        let data = Data(value.utf8)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let update = SecItemUpdate(synchronizableQuery(account) as CFDictionary, attributes as CFDictionary)
        if update == errSecSuccess { return true }
        guard update == errSecItemNotFound else { return false }
        var item = synchronizableQuery(account)
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let added = SecItemAdd(item as CFDictionary, nil)
        guard added == errSecDuplicateItem else { return added == errSecSuccess }
        return SecItemUpdate(synchronizableQuery(account) as CFDictionary, attributes as CFDictionary) == errSecSuccess
    }

    @discardableResult
    static func clearSynchronizable(_ account: String) -> Bool {
        let status = SecItemDelete(synchronizableQuery(account) as CFDictionary)
        // No iCloud Keychain capability means no shared item exists to clear;
        // local sign-out must continue normally in that case.
        return status == errSecSuccess || status == errSecItemNotFound
            || status == errSecNotAvailable || status == errSecMissingEntitlement
    }

    /// Whether an item exists but cannot be read yet — a device that has not been
    /// unlocked since boot.
    ///
    /// Worth distinguishing from "no credential": they are different states, and
    /// treating a locked device as a signed-out one silently drops a perfectly
    /// good session and browses as a guest until the next launch.
    static func isLocked(_ account: String) -> Bool {
        local.isLocked(account)
    }

    private static func synchronizableQuery(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: synchronizableService,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: true,
        ]
    }
}

/// The local, non-synchronizable half of [Keychain].
///
/// ## One item, read once per launch
///
/// Ad-hoc builds get a new code-signing identity on every update. macOS then
/// treats each Keychain item the app created under the previous build as one
/// more thing the listener must approve, so storing every secret as its own
/// item produced a stack of prompts at launch. Local credentials now live
/// together in one Keychain-encrypted payload under a single item. That item is
/// read once on first successful access (in practice, during launch) and the
/// decoded values are cached in memory for the rest of the process; reads do not
/// return to the Keychain per credential. Writes update the same single item.
/// This reduces prompts to at most one per ad-hoc update, though only stable
/// signing can remove that last one.
///
/// The iCloud-synchronizable shared session deliberately remains its own item
/// in [Keychain]: it has a different service, accessibility class and sync
/// semantics, and it is the only credential that is meant to travel between
/// devices.
final class KeychainCredentialStore {
    /// Reserved account for the consolidated local payload. Not a valid key for
    /// callers; legacy per-account items under [service] are migrated here.
    static let reservedBundleAccount = "__bitchord.credentials.v1__"

    private enum LoadState {
        case notLoaded
        case loaded
        case locked
        case unavailable
    }

    let service: String
    private let bundleAccount: String
    private let backend: KeychainBackend
    private let stateLock = NSLock()
    private var loadState: LoadState = .notLoaded
    private var values: [String: String] = [:]
    /// Set when legacy credentials were read into memory but the consolidated
    /// bundle could not yet be stored. The next write retries that persistence.
    private var needsBundlePersist = false
    /// Legacy items that could not be removed after migration; retried after
    /// the consolidated payload is next written successfully and on clear.
    private var legacyLeftovers: Set<String> = []

    init(
        service: String,
        backend: KeychainBackend,
        bundleAccount: String = KeychainCredentialStore.reservedBundleAccount
    ) {
        self.service = service
        self.backend = backend
        self.bundleAccount = bundleAccount
    }

    /// Read a value, or nil when there is none or the store is unavailable.
    func get(_ account: String) -> String? {
        read(account).value
    }

    /// A failed read and a missing item require different persistence decisions.
    func read(_ account: String) -> (value: String?, available: Bool) {
        stateLock.lock()
        defer { stateLock.unlock() }
        ensureLoadedLocked()
        guard loadState == .loaded else { return (nil, false) }
        guard account != bundleAccount else { return (nil, true) }
        return (values[account], true)
    }

    /// Replace an existing value without a delete/add window that can lose the
    /// previous values if the write fails. The whole bundle is updated in one
    /// Keychain operation and only committed to memory after that succeeds.
    @discardableResult
    func put(_ account: String, _ value: String?) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        ensureLoadedLocked()
        guard loadState == .loaded else { return false }
        guard account != bundleAccount else { return false }
        guard let value, !value.isEmpty else { return clearLocked(account) }
        if values[account] == value {
            if needsBundlePersist {
                guard persistLocked(values) else { return false }
                needsBundlePersist = false
            }
            return true
        }
        var next = values
        next[account] = value
        guard persistLocked(next) else { return false }
        values = next
        needsBundlePersist = false
        return true
    }

    @discardableResult
    func clear(_ account: String) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        ensureLoadedLocked()
        guard loadState == .loaded else { return false }
        return clearLocked(account)
    }

    /// Whether the store could not be read yet because the device has not been
    /// unlocked since boot. A locked read is not cached as final: once the
    /// device unlocks, the next access tries the bundle again and loads it for
    /// the rest of the process.
    func isLocked(_ account: String) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        ensureLoadedLocked()
        return loadState == .locked
    }

    // MARK: - Bundle load and migration

    private func ensureLoadedLocked() {
        // A successful load is cached for the process lifetime. A locked read
        // is worth retrying after first unlock; an unavailable/malformed store
        // is not, so it cannot turn every credential read into another prompt.
        guard loadState == .notLoaded || loadState == .locked else { return }
        var query = bundleQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let response = backend.copyMatching(query)
        switch response.status {
        case errSecSuccess:
            guard let data = response.result as? Data,
                  let decoded = try? JSONDecoder().decode([String: String].self, from: data) else {
                NSLog("[BitChord] Keychain credential bundle could not be decoded")
                loadState = .unavailable
                return
            }
            values = decoded
            loadState = .loaded
        case errSecItemNotFound:
            migrateLegacyLocked()
        case errSecInteractionNotAllowed:
            loadState = .locked
        default:
            NSLog("[BitChord] Keychain credential bundle read failed: %d", response.status)
            loadState = .unavailable
        }
    }

    /// Fold the old one-item-per-credential layout into the bundle once. The
    /// legacy items are removed only after the bundle has been stored, so a
    /// failed migration cannot lose credentials.
    ///
    /// The scan enumerates accounts first and reads each secret on its own
    /// single-item query: the Security framework only returns data for a
    /// unique match, and a bulk query that also asks for every item's data is
    /// rejected with `errSecParam` before it returns anything.
    private func migrateLegacyLocked() {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
        ]
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        let response = backend.copyMatching(query)
        if response.status == errSecItemNotFound {
            values = [:]
            loadState = .loaded
            return
        }
        if response.status == errSecInteractionNotAllowed {
            loadState = .locked
            return
        }
        guard response.status == errSecSuccess else {
            NSLog("[BitChord] Keychain legacy credential read failed: %d", response.status)
            loadState = .unavailable
            return
        }
        let items: [[String: Any]]
        if let many = response.result as? [[String: Any]] {
            items = many
        } else if let one = response.result as? [String: Any] {
            items = [one]
        } else {
            items = []
        }
        var migrated: [String: String] = [:]
        var legacyAccounts: [String] = []
        for item in items {
            guard let account = item[kSecAttrAccount as String] as? String,
                  account != bundleAccount else { continue }
            guard let value = readLegacyValueLocked(account) else { continue }
            migrated[account] = value
            legacyAccounts.append(account)
        }
        values = migrated
        loadState = .loaded
        guard !migrated.isEmpty else { return }
        legacyLeftovers.formUnion(legacyAccounts)
        if persistLocked(migrated) {
            needsBundlePersist = false
        } else {
            // Keep the legacy copies for the next launch; memory still serves
            // this session, and a later successful write retries both the
            // bundle persistence and the legacy cleanup.
            needsBundlePersist = true
        }
    }

    /// One legacy item's secret, on the single-item query the Security
    /// framework requires for returning data. An item that cannot be read is
    /// left in place: it is neither migrated nor deleted, so a transient
    /// failure cannot lose or skip a credential permanently.
    private func readLegacyValueLocked(_ account: String) -> String? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let response = backend.copyMatching(query)
        guard response.status == errSecSuccess,
              let data = response.result as? Data,
              let value = String(data: data, encoding: .utf8) else {
            if response.status != errSecItemNotFound {
                NSLog("[BitChord] Keychain legacy item %@ could not be read: %d", account, response.status)
            }
            return nil
        }
        return value
    }

    private func clearLocked(_ account: String) -> Bool {
        guard account != bundleAccount else { return false }
        if values[account] != nil {
            var next = values
            next.removeValue(forKey: account)
            if next.isEmpty {
                guard deleteBundleLocked() else { return false }
            } else {
                guard persistLocked(next) else { return false }
            }
            values = next
            needsBundlePersist = false
        }
        // Clearing always removes any matching legacy item too. That closes the
        // sign-out hole where a leftover item from a failed migration could be
        // read back on the next launch after the bundle itself was deleted.
        return deleteLegacyLocked(account)
    }

    private func persistLocked(_ next: [String: String]) -> Bool {
        guard let data = try? JSONEncoder().encode(next) else { return false }
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let update = backend.update(bundleQuery(), attributes)
        if update == errSecSuccess {
            cleanupLegacyLocked()
            return true
        }
        if update != errSecItemNotFound {
            NSLog("[BitChord] Keychain credential bundle update failed: %d", update)
            return false
        }
        var item = bundleQuery()
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        item[kSecAttrSynchronizable as String] = false
        let added = backend.add(item)
        if added == errSecSuccess {
            cleanupLegacyLocked()
            return true
        }
        if added == errSecDuplicateItem {
            let retried = backend.update(bundleQuery(), attributes)
            if retried == errSecSuccess {
                cleanupLegacyLocked()
                return true
            }
            NSLog("[BitChord] Keychain credential bundle update failed: %d", retried)
            return false
        }
        NSLog("[BitChord] Keychain credential bundle add failed: %d", added)
        return false
    }

    private func deleteBundleLocked() -> Bool {
        let status = backend.delete(bundleQuery())
        if status == errSecSuccess || status == errSecItemNotFound {
            cleanupLegacyLocked()
            return true
        }
        NSLog("[BitChord] Keychain credential bundle delete failed: %d", status)
        return false
    }

    private func cleanupLegacyLocked() {
        guard !legacyLeftovers.isEmpty else { return }
        for account in Array(legacyLeftovers) { _ = deleteLegacyLocked(account) }
    }

    @discardableResult
    private func deleteLegacyLocked(_ account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = backend.delete(query)
        if status == errSecSuccess || status == errSecItemNotFound {
            legacyLeftovers.remove(account)
            return true
        }
        legacyLeftovers.insert(account)
        return false
    }

    private func bundleQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: bundleAccount,
        ]
    }
}
