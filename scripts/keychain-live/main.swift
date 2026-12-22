import Foundation
import Security

// Live checks for the consolidated credential bundle against the real
// Security framework, on a throwaway service.
//
// The fake-backend harness proves the store's logic; this proves the query
// shapes are ones the framework actually accepts — the fake once approved a
// bulk query that asks for every item's data, which the real framework
// rejects with errSecParam, and nothing but the real framework can catch
// that class of mistake.
//
// Everything here happens inside a service named for this run, and every item
// in it is created by this process, so no prompt appears and no real app
// credential is read, changed or deleted. The service is emptied on exit.

private var checks = 0
private var failures = 0

private func check(_ label: String, _ ok: Bool, _ detail: String = "") {
    checks += 1
    if ok {
        print("  ok   \(label)\(detail.isEmpty ? "" : " — \(detail)")")
    } else {
        failures += 1
        print("  FAIL \(label)\(detail.isEmpty ? "" : " — \(detail)")")
    }
}

private let service = "test.bitchord.live.\(UUID().uuidString)"
private let reserved = KeychainCredentialStore.reservedBundleAccount

private func add(_ account: String, _ value: String) -> OSStatus {
    let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: account,
        kSecValueData as String: Data(value.utf8),
        kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        kSecAttrSynchronizable as String: false,
    ]
    return SecItemAdd(query as CFDictionary, nil)
}

private func exists(_ account: String) -> Bool {
    let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: account,
        kSecReturnAttributes as String: true,
    ]
    return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
}

private func deleteAll() {
    let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
    ]
    SecItemDelete(query as CFDictionary)
}

// The query shapes the store builds must be accepted by the framework at all.
do {
    var bulk: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
    ]
    bulk[kSecReturnAttributes as String] = true
    bulk[kSecMatchLimit as String] = kSecMatchLimitAll
    check("an attributes-only scan of every item is a valid query",
          SecItemCopyMatching(bulk as CFDictionary, nil) == errSecItemNotFound)

    var bulkWithData = bulk
    bulkWithData[kSecReturnData as String] = true
    check("a bulk scan that also asks for data is rejected (errSecParam)",
          SecItemCopyMatching(bulkWithData as CFDictionary, nil) == errSecParam)
}

// Migration, consolidation and cleanup against the real keychain.
do {
    deleteAll()
    precondition(add("ytmusic.cookie", "live-cookie") == errSecSuccess)
    precondition(add("discord_token", "live-token") == errSecSuccess)

    let store = KeychainCredentialStore(service: service, backend: SecurityKeychainBackend())

    check("the legacy cookie migrates", store.get("ytmusic.cookie") == "live-cookie")
    check("the second legacy item migrates", store.read("discord_token").value == "live-token")
    check("migration leaves exactly one item", !exists("ytmusic.cookie") && !exists("discord_token") && exists(reserved))
    check("a new write joins the consolidated bundle", store.put("later", "value"))
    check("clearing removes the account and keeps the bundle",
          store.clear("later") && store.get("later") == nil && exists(reserved))
    check("clearing the last account deletes the bundle",
          store.clear("ytmusic.cookie") && store.clear("discord_token") && !exists(reserved))
    check("an empty store reads as available", store.read("anything").available && store.get("anything") == nil)
}

deleteAll()

print(failures == 0 ? "all \(checks) live checks passed" : "\(failures) of \(checks) live checks FAILED")
exit(failures == 0 ? 0 : 1)
