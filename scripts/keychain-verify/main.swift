import Foundation
import Security

// Regression checks for the consolidated local credential bundle.
//
// The real app's Keychain.swift is compiled in, but the Security backend is
// replaced with an in-memory fake. Nothing here reads, changes or deletes a real
// login-keychain item, and the fake lets the checks observe retry behavior and
// the exact single-item payload.

private let service = "test.bitchord.credentials"
private let reserved = KeychainCredentialStore.reservedBundleAccount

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

private func encoded(_ values: [String: String]) -> Data {
    try! JSONEncoder().encode(values)
}

private func decoded(_ item: FakeKeychainBackend.Item?) -> [String: String]? {
    guard let data = item?.data else { return nil }
    return try? JSONDecoder().decode([String: String].self, from: data)
}

private final class FakeKeychainBackend: KeychainBackend {
    struct Item {
        var service: String
        var account: String
        var data: Data
        var accessible: String?
        var synchronizable: Bool
    }

    var items: [Item] = []
    var copyCalls = 0
    var updateCalls = 0
    var addCalls = 0
    var deleteCalls = 0
    var copyHandler: (([String: Any]) -> (status: OSStatus, result: AnyObject?)?)?
    var updateFailure: OSStatus?
    var addFailure: OSStatus?
    var deleteFailures: [String: OSStatus] = [:]
    var legacyReturnsSingleDictionary = false

    func seedLegacy(account: String, data: Data, service: String = service) {
        items.append(Item(
            service: service,
            account: account,
            data: data,
            accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String,
            synchronizable: false
        ))
    }

    func seedBundle(_ values: [String: String], service: String = service) {
        items.append(Item(
            service: service,
            account: reserved,
            data: encoded(values),
            accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String,
            synchronizable: false
        ))
    }

    func bundleItem(service: String = service) -> Item? {
        items.first { $0.service == service && $0.account == reserved }
    }

    func legacyItems(service: String = service) -> [Item] {
        items.filter { $0.service == service && $0.account != reserved }
    }

    func copyMatching(_ query: [String: Any]) -> (status: OSStatus, result: AnyObject?) {
        copyCalls += 1
        if let handler = copyHandler, let answer = handler(query) { return answer }
        let service = query[kSecAttrService as String] as? String ?? ""
        if let account = query[kSecAttrAccount as String] as? String {
            guard let item = items.first(where: { $0.service == service && $0.account == account }) else {
                return (errSecItemNotFound, nil)
            }
            if (query[kSecReturnData as String] as? Bool) == true {
                return (errSecSuccess, item.data as AnyObject)
            }
            return (errSecSuccess, [kSecAttrAccount as String: item.account] as AnyObject)
        }
        let matched = items.filter { $0.service == service }
        if matched.isEmpty { return (errSecItemNotFound, nil) }
        // The real framework only returns data for a unique match: a bulk
        // query that also asks for data is rejected with errSecParam before
        // anything is returned. Enforce that here so an invalid query shape
        // cannot pass these checks.
        if (query[kSecReturnData as String] as? Bool) == true {
            return (errSecParam, nil)
        }
        let rows: [[String: Any]] = matched.map { item in
            [kSecAttrAccount as String: item.account]
        }
        if legacyReturnsSingleDictionary, rows.count == 1 {
            return (errSecSuccess, rows[0] as AnyObject)
        }
        return (errSecSuccess, rows as AnyObject)
    }

    func update(_ query: [String: Any], _ attributes: [String: Any]) -> OSStatus {
        updateCalls += 1
        if let failure = updateFailure { return failure }
        let service = query[kSecAttrService as String] as? String ?? ""
        guard let account = query[kSecAttrAccount as String] as? String,
              let index = items.firstIndex(where: { $0.service == service && $0.account == account })
        else { return errSecItemNotFound }
        if let data = attributes[kSecValueData as String] as? Data {
            items[index].data = data
        }
        if let accessible = attributes[kSecAttrAccessible as String] as? String {
            items[index].accessible = accessible
        }
        return errSecSuccess
    }

    func add(_ query: [String: Any]) -> OSStatus {
        addCalls += 1
        if let failure = addFailure { return failure }
        let service = query[kSecAttrService as String] as? String ?? ""
        let account = query[kSecAttrAccount as String] as? String ?? ""
        if items.contains(where: { $0.service == service && $0.account == account }) {
            return errSecDuplicateItem
        }
        items.append(Item(
            service: service,
            account: account,
            data: query[kSecValueData as String] as? Data ?? Data(),
            accessible: query[kSecAttrAccessible as String] as? String,
            synchronizable: (query[kSecAttrSynchronizable as String] as? Bool) ?? false
        ))
        return errSecSuccess
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        deleteCalls += 1
        let service = query[kSecAttrService as String] as? String ?? ""
        guard let account = query[kSecAttrAccount as String] as? String else {
            return errSecParam
        }
        if let failure = deleteFailures[account] { return failure }
        guard let index = items.firstIndex(where: { $0.service == service && $0.account == account }) else {
            return errSecItemNotFound
        }
        items.remove(at: index)
        return errSecSuccess
    }
}

private func makeStore(_ fake: FakeKeychainBackend) -> KeychainCredentialStore {
    KeychainCredentialStore(service: service, backend: fake)
}

print("keychain: consolidated credential bundle")

// 1. Writes go to one item, reads are cached, and failure rolls back memory.
do {
    let fake = FakeKeychainBackend()
    let store = makeStore(fake)
    let fresh = store.read("ytmusic.cookie")
    check("a fresh store reads as empty and available", fresh.value == nil && fresh.available)

    check("saving the first credential succeeds", store.put("ytmusic.cookie", "cookie-a"))
    check("one Keychain item holds the bundle", fake.items.count == 1 && fake.items.first?.account == reserved)
    check("bundle is a local-only AfterFirstUnlockThisDeviceOnly item",
          fake.bundleItem()?.synchronizable == false
            && fake.bundleItem()?.accessible == (kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String))
    check("bundle payload is a JSON [String: String] dictionary",
          decoded(fake.bundleItem()) == ["ytmusic.cookie": "cookie-a"])

    let copiesAfterFirstWrite = fake.copyCalls
    let addsAfterFirstWrite = fake.addCalls
    check("a second credential updates the same single item",
          store.put("discord_token", "token-b") && fake.items.count == 1 && fake.addCalls == addsAfterFirstWrite)
    check("both credentials are in the single payload",
          decoded(fake.bundleItem()) == ["ytmusic.cookie": "cookie-a", "discord_token": "token-b"])
    check("reads return the cached values",
          store.get("ytmusic.cookie") == "cookie-a"
            && store.read("discord_token").value == "token-b"
            && store.read("discord_token").available)
    check("reads never go back to the Keychain after load", fake.copyCalls == copiesAfterFirstWrite,
          "\(fake.copyCalls) lookups")

    check("updating one credential rewrites only the bundle",
          store.put("ytmusic.cookie", "cookie-new") && fake.items.count == 1
            && decoded(fake.bundleItem())?["ytmusic.cookie"] == "cookie-new")
    check("unchanged put is a no-op",
          store.put("ytmusic.cookie", "cookie-new")
            && decoded(fake.bundleItem())?["discord_token"] == "token-b")

    fake.updateFailure = errSecAuthFailed
    check("failed write is reported", !store.put("ytmusic.cookie", "cookie-lost"))
    check("failed write leaves cached value untouched", store.get("ytmusic.cookie") == "cookie-new")
    check("failed write leaves stored payload untouched", decoded(fake.bundleItem())?["ytmusic.cookie"] == "cookie-new")
    fake.updateFailure = nil

    check("clearing one credential persists the remaining bundle",
          store.clear("discord_token") && store.get("discord_token") == nil
            && decoded(fake.bundleItem()) == ["ytmusic.cookie": "cookie-new"])
    fake.deleteFailures[reserved] = errSecAuthFailed
    check("failed bundle delete is reported", !store.clear("ytmusic.cookie"))
    check("failed bundle delete keeps the credential readable", store.get("ytmusic.cookie") == "cookie-new")
    fake.deleteFailures[reserved] = nil
    check("clearing the last credential deletes the bundle",
          store.clear("ytmusic.cookie") && store.get("ytmusic.cookie") == nil
            && store.read("ytmusic.cookie").available && fake.items.isEmpty)
    check("all normal operations after load stayed cached", fake.copyCalls == copiesAfterFirstWrite)
}

// 2. Legacy per-credential items migrate once and are removed after the bundle lands.
do {
    let fake = FakeKeychainBackend()
    fake.seedLegacy(account: "ytmusic.cookie", data: Data("legacy-cookie".utf8))
    fake.seedLegacy(account: "discord_token", data: Data("legacy-token".utf8))
    let malformed = Data([0xff, 0xfe, 0xfd])
    fake.seedLegacy(account: "broken", data: malformed)
    let store = makeStore(fake)

    check("a legacy cookie is migrated", store.get("ytmusic.cookie") == "legacy-cookie")
    let token = store.read("discord_token")
    check("all valid legacy credentials are migrated", token.value == "legacy-token" && token.available)
    let broken = store.read("broken")
    check("malformed legacy data does not make the store unavailable", broken.value == nil && broken.available)
    check("migration used one bundle lookup, one legacy scan and one read per item", fake.copyCalls == 5,
          "\(fake.copyCalls) lookups")
    check("migration writes one consolidated item",
          fake.bundleItem() != nil && decoded(fake.bundleItem()) == [
            "ytmusic.cookie": "legacy-cookie", "discord_token": "legacy-token",
          ])
    check("valid legacy items are deleted after the bundle is stored",
          fake.legacyItems().map(\.account) == ["broken"])
    check("malformed legacy item is preserved rather than destroyed",
          fake.legacyItems().first?.data == malformed)
    let afterLoad = fake.copyCalls
    _ = store.get("ytmusic.cookie")
    _ = store.read("discord_token")
    _ = store.read("missing")
    check("migrated reads are served from memory", fake.copyCalls == afterLoad)
}

do {
    let fake = FakeKeychainBackend()
    fake.seedLegacy(account: "solo", data: Data("value".utf8))
    fake.legacyReturnsSingleDictionary = true
    let store = makeStore(fake)
    check("migration accepts a single legacy dictionary result", store.get("solo") == "value")
    check("the single legacy item is removed after migration",
          fake.legacyItems().isEmpty && decoded(fake.bundleItem()) == ["solo": "value"])
}

// 3. Migration failures keep serving memory and retry persistence/cleanup.
do {
    let fake = FakeKeychainBackend()
    fake.seedLegacy(account: "a", data: Data("1".utf8))
    fake.seedLegacy(account: "b", data: Data("2".utf8))
    fake.addFailure = errSecAuthFailed
    let store = makeStore(fake)

    check("legacy values remain available when bundle persistence fails",
          store.get("a") == "1" && store.get("b") == "2")
    check("failed migration leaves no partial bundle", fake.bundleItem() == nil)
    check("failed migration leaves legacy copies intact",
          Set(fake.legacyItems().map(\.account)) == ["a", "b"])

    fake.addFailure = nil
    check("a later write persists the migrated credentials", store.put("c", "3"))
    check("retried bundle contains old and new credentials",
          decoded(fake.bundleItem()) == ["a": "1", "b": "2", "c": "3"])
    check("legacy items are cleaned after the retry", fake.legacyItems().isEmpty)
}

do {
    let fake = FakeKeychainBackend()
    fake.seedLegacy(account: "a", data: Data("1".utf8))
    fake.addFailure = errSecAuthFailed
    let store = makeStore(fake)
    check("legacy value is available before persistence retry", store.get("a") == "1")
    fake.addFailure = nil
    check("same-value put retries pending bundle persistence", store.put("a", "1"))
    check("same-value retry stores the bundle and removes the legacy item",
          decoded(fake.bundleItem()) == ["a": "1"] && fake.legacyItems().isEmpty)
}

// 4. Failed legacy cleanup is retried and cannot fake a durable sign-out.
do {
    let fake = FakeKeychainBackend()
    fake.seedLegacy(account: "a", data: Data("1".utf8))
    fake.seedLegacy(account: "b", data: Data("2".utf8))
    fake.deleteFailures["b"] = errSecAuthFailed
    let store = makeStore(fake)

    check("migration still reads both legacy values",
          store.get("a") == "1" && store.get("b") == "2")
    check("bundle persists even when legacy cleanup fails",
          decoded(fake.bundleItem()) == ["a": "1", "b": "2"])
    check("failed legacy delete remains visible for retry",
          fake.legacyItems().map(\.account) == ["b"])
    fake.deleteFailures["b"] = nil
    check("next successful write retries legacy cleanup", store.put("c", "3"))
    check("legacy leftovers are gone after retry", fake.legacyItems().isEmpty)
}

do {
    let fake = FakeKeychainBackend()
    fake.seedLegacy(account: "a", data: Data("1".utf8))
    fake.deleteFailures["a"] = errSecAuthFailed
    let store = makeStore(fake)

    check("migrated value is served while its legacy item lingers", store.get("a") == "1")
    check("bundle was stored before cleanup failed", decoded(fake.bundleItem()) == ["a": "1"])
    check("clear reports failure while a legacy leftover cannot be deleted", !store.clear("a"))
    fake.deleteFailures["a"] = nil
    check("retrying clear removes the legacy leftover", store.clear("a"))
    check("nothing remains after the successful sign-out retry",
          store.get("a") == nil && fake.items.isEmpty)
}

do {
    let fake = FakeKeychainBackend()
    fake.seedBundle(["a": "1"])
    fake.seedLegacy(account: "broken", data: Data([0xff, 0xfe]))
    let store = makeStore(fake)
    check("an existing bundle loads without scanning legacy items",
          store.get("a") == "1" && fake.copyCalls == 1)
    check("clear removes a stale legacy item even when the bundle exists", store.clear("broken"))
    check("stale legacy cleanup leaves the bundle untouched",
          fake.legacyItems().isEmpty && decoded(fake.bundleItem()) == ["a": "1"])
}

// 5. Locked reads are unavailable (not empty), retry after unlock; other
//    failures are cached and never overwrite anything.
do {
    let fake = FakeKeychainBackend()
    fake.seedBundle(["ytmusic.cookie": "cookie"])
    var locked = true
    fake.copyHandler = { _ in locked ? (errSecInteractionNotAllowed, nil) : nil }
    let store = makeStore(fake)

    let lockedRead = store.read("ytmusic.cookie")
    check("locked store answers unavailable, not signed out",
          lockedRead.value == nil && !lockedRead.available)
    check("locked store reports locked", store.isLocked("ytmusic.cookie"))
    check("locked store refuses writes",
          !store.put("ytmusic.cookie", "new") && !store.clear("ytmusic.cookie"))
    check("locked accesses do not mutate the Keychain",
          fake.updateCalls == 0 && fake.addCalls == 0 && fake.deleteCalls == 0)

    locked = false
    check("after unlock the next access loads the bundle", store.get("ytmusic.cookie") == "cookie")
    check("unlocked store no longer reports locked", !store.isLocked("ytmusic.cookie"))
    let loaded = fake.copyCalls
    _ = store.read("ytmusic.cookie")
    check("successful post-unlock load is cached", fake.copyCalls == loaded)
}

do {
    let fake = FakeKeychainBackend()
    fake.seedLegacy(account: "a", data: Data("1".utf8))
    var locked = true
    fake.copyHandler = { query in
        let account = query[kSecAttrAccount as String] as? String
        if account == reserved { return (errSecItemNotFound, nil) }
        return locked ? (errSecInteractionNotAllowed, nil) : nil
    }
    let store = makeStore(fake)

    let read = store.read("a")
    check("locked legacy migration answers unavailable and locked",
          read.value == nil && !read.available && store.isLocked("a"))
    check("locked migration neither writes nor deletes",
          fake.bundleItem() == nil && fake.legacyItems().count == 1
            && fake.updateCalls == 0 && fake.addCalls == 0 && fake.deleteCalls == 0)
    locked = false
    check("unlocked legacy migration completes on retry", store.get("a") == "1")
    check("unlocked migration writes one bundle and removes legacy",
          decoded(fake.bundleItem()) == ["a": "1"] && fake.legacyItems().isEmpty)
}

do {
    let fake = FakeKeychainBackend()
    fake.seedBundle(["ytmusic.cookie": "cookie"])
    fake.copyHandler = { _ in (errSecAuthFailed, nil) }
    let store = makeStore(fake)

    let failed = store.read("ytmusic.cookie")
    check("a failed Keychain read answers unavailable",
          failed.value == nil && !failed.available)
    check("a failed read is not misreported as locked", !store.isLocked("ytmusic.cookie"))
    let copies = fake.copyCalls
    check("unavailable store refuses writes",
          !store.put("ytmusic.cookie", "new") && !store.clear("ytmusic.cookie"))
    check("unavailable state is cached to avoid repeated prompts",
          fake.copyCalls == copies && copies == 1)
}

do {
    let fake = FakeKeychainBackend()
    let corrupt = Data("not a json bundle".utf8)
    fake.items.append(FakeKeychainBackend.Item(
        service: service,
        account: reserved,
        data: corrupt,
        accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String,
        synchronizable: false
    ))
    let store = makeStore(fake)

    let read = store.read("ytmusic.cookie")
    check("a malformed bundle answers unavailable", read.value == nil && !read.available)
    check("malformed bundle is never overwritten",
          !store.put("ytmusic.cookie", "new") && !store.clear("ytmusic.cookie"))
    check("malformed bundle bytes and Keychain state are untouched",
          fake.bundleItem()?.data == corrupt && fake.copyCalls == 1
            && fake.updateCalls == 0 && fake.addCalls == 0 && fake.deleteCalls == 0)
}

// 6. The reserved account is not a caller key; empty values clear normally.
do {
    let fake = FakeKeychainBackend()
    let store = makeStore(fake)
    check("reserved bundle account cannot be written", !store.put(reserved, "secret"))
    check("reserved bundle account cannot be cleared", !store.clear(reserved))
    check("reserved bundle account reads as missing", store.get(reserved) == nil)
    check("empty value clears a stored credential",
          store.put("a", "1") && store.put("a", "") && store.get("a") == nil)
    check("clearing a missing credential succeeds", store.clear("missing"))
}

print(failures == 0 ? "\nall \(checks) checks passed" : "\n\(failures) of \(checks) checks FAILED")
exit(failures == 0 ? 0 : 1)
