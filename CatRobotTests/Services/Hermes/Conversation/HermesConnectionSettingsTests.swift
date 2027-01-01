import Security
import XCTest
@testable import CatRobot

/// 通常会話の接続設定。キーはプロファイルを含む接続先ごとに保存し、ターンごとに読む。
@MainActor
final class HermesConnectionSettingsTests: XCTestCase {
    private struct Fixture {
        let name: String
        let defaults: UserDefaults
        let keys: HermesKeyStoresFake
        let settings: HermesConnectionSettings
        func tearDown() { defaults.removePersistentDomain(forName: name) }
    }

    private func makeFixture(endpoint: String? = nil, keys: HermesKeyStoresFake = HermesKeyStoresFake()) -> Fixture {
        let name = "hermes-connection-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        if let endpoint { defaults.set(endpoint, forKey: HermesConnectionSettings.endpointKey) }
        return Fixture(name: name, defaults: defaults, keys: keys,
                       settings: HermesConnectionSettings(defaults: defaults, credentials: { keys.store(for: $0) }))
    }

    private func connection(_ endpoint: String, _ key: String) -> HermesConnection {
        HermesConnection(endpoint: URL(string: endpoint)!, credential: HermesCredential(apiKey: key))
    }

    func testRootHTTPSEndpointsAreNormalizedToOneOrigin() {
        let cases = [("https://Hermes.Example:8443", "https://hermes.example:8443"),
                     ("HTTPS://hermes.example/", "https://hermes.example"),
                     ("https://hermes.example:443/", "https://hermes.example"),
                     ("  https://192.168.0.202:18644\n", "https://192.168.0.202:18644")]
        for (input, expected) in cases {
            XCTAssertEqual(HermesConnectionSettings.endpoint(from: input)?.absoluteString, expected, input)
        }
    }

    func testProfileURLsAcceptOnlyAnUnescapedHermesProfileName() throws {
        let root = "https://hermes.example"
        for name in ["catrobot", "agent_1-2", String(repeating: "a", count: 64)] {
            let url = try XCTUnwrap(HermesConnectionSettings.endpoint(from: "HTTPS://HERMES.example:443/p/\(name)/"))
            XCTAssertEqual(url.absoluteString, root + "/p/" + name)
            XCTAssertEqual(HermesConnection.origin(of: url), url.absoluteString)
        }
        for path in ["/p", "/p/", "/p/-a", "/p/a.b", "/p/../a", "/p/a//", "/p/a/v1", "/p/%61",
                     "/p/%2F", "/p/a%2Fb", "/p/a?q=1", "/p/a#x", "/p/" + String(repeating: "a", count: 65)] {
            XCTAssertNil(HermesConnectionSettings.endpoint(from: root + path), path)
        }
    }

    func testSwitchingProfileOnSameHostSeparatesCredentialsAcrossRestarts() async throws {
        let f = makeFixture(); defer { f.tearDown() }
        let root = "https://hermes.example"
        let robot = root + "/p/catrobot"
        try await f.settings.save(endpointText: root, apiKey: "default-key")
        f.settings.models.select(effort: .high)
        var draft = HermesConnectionSettings.Draft(endpointText: root)
        draft.apiKey = "unsaved-key"
        draft.endpointText = robot
        XCTAssertEqual(draft.apiKey, "")
        try await f.settings.beginSave(draft: draft).value
        let missing = await f.settings.connection()
        XCTAssertNil(missing)
        XCTAssertNil(f.settings.models.current.effort)
        XCTAssertFalse(f.settings.hasSavedKey)
        try await f.settings.save(endpointText: robot, apiKey: "robot-key")
        let selected = await f.settings.connection()
        XCTAssertEqual(selected, connection(robot, "robot-key"))
        XCTAssertEqual(selected?.origin, robot)
        XCTAssertFalse(f.settings.hasSavedKey(for: root))
        let keys = f.keys
        let reloaded = HermesConnectionSettings(defaults: f.defaults, credentials: { keys.store(for: $0) })
        let restored = await reloaded.connection()
        XCTAssertEqual(restored, selected)
        try await f.settings.save(endpointText: root, apiKey: "")
        let original = await f.settings.connection()
        XCTAssertEqual(original, connection(root, "default-key"))
        XCTAssertEqual(f.settings.models.current.effort, .high)
    }

    func testEndpointsThatCouldSendTheKeySomewhereElseAreRefused() {
        let refused = ["http://hermes.example", "ftp://hermes.example", "hermes.example", "", "https://",
                       "https://user:pw@hermes.example", "https://@hermes.example",
                       "https://hermes.example/v1", "https://hermes.example//",
                       "https://hermes.example/?a=1", "https://hermes.example?", "https://hermes.example/#x", "https://hermes.example#",
                       "https://hermes.example:0", "https://hermes.example:99999", "https://[::1]:8443", "https://ho st"]
        for input in refused {
            XCTAssertNil(HermesConnectionSettings.endpoint(from: input), input)
        }
    }

    func testTheKeyIsSavedForTheEndpointOriginAndUsedOnlyThere() async throws {
        let f = makeFixture(); defer { f.tearDown() }
        try await f.settings.save(endpointText: "https://hermes.example:8443", apiKey: "  key-a\n")
        let current = await f.settings.connection()
        XCTAssertEqual(current, connection("https://hermes.example:8443", "key-a"), "pasted whitespace is not part of the key")
        XCTAssertEqual(f.defaults.string(forKey: HermesConnectionSettings.endpointKey), "https://hermes.example:8443")
        let saved = await f.keys.savedKey(for: "https://hermes.example:8443")
        XCTAssertEqual(saved, HermesCredential(apiKey: "key-a"))
        XCTAssertEqual(f.keys.requestedOrigins, ["https://hermes.example:8443"])
        XCTAssertTrue(f.settings.hasSavedKey)
    }

    func testChangingTheOriginNeverSendsTheOldKey() async throws {
        let f = makeFixture(); defer { f.tearDown() }
        try await f.settings.save(endpointText: "https://a.example", apiKey: "key-a")
        try await f.settings.save(endpointText: "https://b.example:8443", apiKey: "")
        let unconfigured = await f.settings.connection()
        XCTAssertNil(unconfigured, "the key saved for a.example must not go to b.example")
        XCTAssertFalse(f.settings.hasSavedKey)
        try await f.settings.save(endpointText: "https://b.example:8443", apiKey: "key-b")
        let b = await f.settings.connection()
        XCTAssertEqual(b, connection("https://b.example:8443", "key-b"))
        try await f.settings.save(endpointText: "https://a.example/", apiKey: "")
        let a = await f.settings.connection()
        XCTAssertEqual(a, connection("https://a.example", "key-a"), "an origin keeps the key saved for it")
    }

    func testARefusedEndpointChangesNothing() async throws {
        let f = makeFixture(); defer { f.tearDown() }
        try await f.settings.save(endpointText: "https://a.example", apiKey: "key-a")
        do {
            try await f.settings.save(endpointText: "http://a.example", apiKey: "key-x")
            XCTFail("an insecure endpoint must be refused")
        } catch {
            XCTAssertEqual(error as? HermesConnectionSettings.SaveError, .invalidEndpoint)
        }
        XCTAssertEqual(f.settings.endpoint?.absoluteString, "https://a.example")
        XCTAssertEqual(f.keys.requestedOrigins, ["https://a.example"], "no key store is opened for a refused endpoint")
        let current = await f.settings.connection()
        XCTAssertEqual(current, connection("https://a.example", "key-a"))
    }

    func testAKeyThatCannotBeSentAsAHeaderIsRefusedWithTheEndpoint() async throws {
        let f = makeFixture(); defer { f.tearDown() }
        for key in ["bad key", "bad\nkey", "鍵"] {
            do {
                try await f.settings.save(endpointText: "https://a.example", apiKey: key)
                XCTFail("\(key.debugDescription) must be refused")
            } catch {
                XCTAssertEqual(error as? HermesConnectionSettings.SaveError, .invalidKey, key.debugDescription)
            }
        }
        XCTAssertNil(f.settings.endpoint, "a refused save stores neither the endpoint nor the key")
        XCTAssertNil(f.defaults.string(forKey: HermesConnectionSettings.endpointKey))
        XCTAssertTrue(f.keys.requestedOrigins.isEmpty)
    }

    func testAKeyThatCannotBeStoredKeepsTheWorkingConnection() async throws {
        let f = makeFixture(); defer { f.tearDown() }
        try await f.settings.save(endpointText: "https://a.example", apiKey: "key-a")
        f.keys.failSaves(for: "https://b.example")
        do {
            try await f.settings.save(endpointText: "https://b.example", apiKey: "key-b")
            XCTFail("the keychain failure must surface")
        } catch {
            XCTAssertNotNil(error as? HermesCredentialStoreError)
        }
        XCTAssertEqual(f.settings.endpoint?.absoluteString, "https://a.example")
        XCTAssertEqual(f.defaults.string(forKey: HermesConnectionSettings.endpointKey), "https://a.example")
        let current = await f.settings.connection()
        XCTAssertEqual(current, connection("https://a.example", "key-a"))
    }

    func testConnectionWaitsForPendingProfileSaveAndKeepsOldConnectionOnFailure() async throws {
        for fails in [false, true] {
            let f = makeFixture()
            defer { f.tearDown() }
            let root = "https://a.example"
            let profile = root + "/p/catrobot"
            let keys = f.keys
            let delayed = DelayedProfileStore(fails: fails)
            let settings = HermesConnectionSettings(defaults: f.defaults, credentials: { origin in
                if origin == profile { return delayed }
                return keys.store(for: origin)
            })
            try await settings.save(endpointText: root, apiKey: "old")
            var draft = HermesConnectionSettings.Draft(endpointText: profile)
            draft.apiKey = "new"
            let save = settings.beginSave(draft: draft)
            await delayed.gate.waitUntilEntered()
            var returned = false
            let read = Task {
                let result = await settings.connection()
                returned = true
                return result
            }
            let early = await pollUntil(timeout: .milliseconds(50)) { returned }
            XCTAssertFalse(early)
            await delayed.gate.open()
            do {
                try await save.value
                XCTAssertFalse(fails)
            } catch {
                XCTAssertTrue(fails)
                XCTAssertEqual(error as? HermesCredentialStoreError, .invalidData)
            }
            let current = await read.value
            XCTAssertEqual(current, fails ? connection(root, "old") : connection(profile, "new"))
        }
    }

    func testASavedEndpointAndItsKeyAreReadAtTheTurnAfterLaunch() async throws {
        let keys = HermesKeyStoresFake()
        try await keys.store(for: "https://a.example").save(HermesCredential(apiKey: "key-a"))
        let f = makeFixture(endpoint: "https://a.example", keys: keys); defer { f.tearDown() }
        XCTAssertEqual(f.settings.endpoint?.absoluteString, "https://a.example")
        let current = await f.settings.connection()
        XCTAssertEqual(current, connection("https://a.example", "key-a"), "no refresh is needed before the first turn")
    }

    func testAStoredEndpointThatIsNotARootHTTPSURLIsIgnored() async throws {
        let keys = HermesKeyStoresFake()
        try await keys.store(for: "http://a.example").save(HermesCredential(apiKey: "key-a"))
        let f = makeFixture(endpoint: "http://a.example", keys: keys); defer { f.tearDown() }
        XCTAssertNil(f.settings.endpoint)
        let current = await f.settings.connection()
        XCTAssertNil(current)
    }

    func testSavingTypedDraftUsesOnlyTheOriginItWasEnteredFor() async throws {
        let f = makeFixture(); defer { f.tearDown() }
        var draft = HermesConnectionSettings.Draft(endpointText: "https://a.example")
        draft.apiKey = "synthetic-a"
        let initialRevision = draft.revision
        draft.endpointText = " HTTPS://A.EXAMPLE:443/ "
        XCTAssertEqual(draft.revision, initialRevision)
        try await f.settings.beginSave(draft: draft).value
        let a = await f.settings.connection()
        XCTAssertEqual(a, connection("https://a.example", "synthetic-a"))

        draft.endpointText = "https://b.example"
        try await f.settings.beginSave(draft: draft).value
        let bWithoutKey = await f.settings.connection()
        let savedB = await f.keys.savedKey(for: "https://b.example")
        XCTAssertNil(bWithoutKey)
        XCTAssertNil(savedB)

        draft.apiKey = "synthetic-b"
        draft.endpointText = "https://"
        draft.apiKey = "synthetic-invalid"
        do {
            try await f.settings.beginSave(draft: draft).value
            XCTFail("invalid drafts must fail before opening a store")
        } catch {
            XCTAssertEqual(error as? HermesConnectionSettings.SaveError, .invalidEndpoint)
        }
        draft.endpointText = "https://b.example"
        try await f.settings.beginSave(draft: draft).value
        let bAfterInvalidation = await f.settings.connection()
        XCTAssertNil(bAfterInvalidation)

        draft.apiKey = "synthetic-new-b"
        try await f.settings.beginSave(draft: draft).value
        let b = await f.settings.connection()
        let savedA = await f.keys.savedKey(for: "https://a.example")
        XCTAssertEqual(b, connection("https://b.example", "synthetic-new-b"))
        XCTAssertEqual(savedA, HermesCredential(apiKey: "synthetic-a"))
    }

    func testDraftCannotShowOrDeleteAnotherOriginsKey() async throws {
        let f = makeFixture(); defer { f.tearDown() }
        try await f.settings.save(endpointText: "https://b.example", apiKey: "key-b")
        try await f.settings.save(endpointText: "https://a.example", apiKey: "key-a")

        XCTAssertFalse(f.settings.hasSavedKey(for: "https://b.example"))
        let mismatched = try await f.settings.deleteKey(for: "https://b.example")
        XCTAssertFalse(mismatched)
        let a = await f.keys.savedKey(for: "https://a.example")
        let b = await f.keys.savedKey(for: "https://b.example")
        XCTAssertEqual(a, HermesCredential(apiKey: "key-a"))
        XCTAssertEqual(b, HermesCredential(apiKey: "key-b"))

        let equivalent = " HTTPS://A.EXAMPLE:443/ "
        XCTAssertTrue(f.settings.hasSavedKey(for: equivalent))
        let deleted = try await f.settings.deleteKey(for: equivalent)
        XCTAssertTrue(deleted)
        let removed = await f.keys.savedKey(for: "https://a.example")
        XCTAssertNil(removed)
    }

    func testDeleteRechecksTheSavedOriginAtExecution() async throws {
        let f = makeFixture(); defer { f.tearDown() }
        let draftAtDecision = "HTTPS://A.EXAMPLE:443/"
        try await f.settings.save(endpointText: "https://a.example", apiKey: "key-a")
        XCTAssertTrue(f.settings.hasSavedKey(for: draftAtDecision))
        try await f.settings.save(endpointText: "https://b.example", apiKey: "key-b")

        let deleted = try await f.settings.deleteKey(for: draftAtDecision)
        XCTAssertFalse(deleted)
        XCTAssertFalse(f.settings.hasSavedKey(for: draftAtDecision))
        XCTAssertTrue(f.settings.hasSavedKey(for: "https://b.example/"))
        let a = await f.keys.savedKey(for: "https://a.example")
        let b = await f.keys.savedKey(for: "https://b.example")
        XCTAssertEqual(a, HermesCredential(apiKey: "key-a"))
        XCTAssertEqual(b, HermesCredential(apiKey: "key-b"))
    }

    func testDeletingTheKeyLeavesTheEndpointWithoutAConnection() async throws {
        let f = makeFixture(); defer { f.tearDown() }
        try await f.settings.save(endpointText: "https://a.example", apiKey: "key-a")
        let deleted = try await f.settings.deleteKey(for: "https://a.example")
        XCTAssertTrue(deleted)
        let current = await f.settings.connection()
        XCTAssertNil(current)
        XCTAssertEqual(f.settings.endpoint?.absoluteString, "https://a.example")
        XCTAssertFalse(f.settings.hasSavedKey)
        let saved = await f.keys.savedKey(for: "https://a.example")
        XCTAssertNil(saved)
    }

    func testRefreshReportsWhetherTheEndpointHasAKeyWithoutReadingOtherOrigins() async throws {
        let keys = HermesKeyStoresFake()
        try await keys.store(for: "https://a.example").save(HermesCredential(apiKey: "key-a"))
        let f = makeFixture(endpoint: "https://a.example", keys: keys); defer { f.tearDown() }
        XCTAssertFalse(f.settings.hasSavedKey)
        await f.settings.refresh()
        XCTAssertTrue(f.settings.hasSavedKey)
        XCTAssertEqual(keys.requestedOrigins, ["https://a.example"])
    }
}

/// origin ごとの鍵置き場（Keychain の代わり）。どの origin の置き場が開かれたかを記録する。
final class HermesKeyStoresFake: @unchecked Sendable {
    private let lock = NSLock()
    private var stores: [String: InMemoryHermesCredentialStore] = [:]
    private var failing: Set<String> = []
    private var requested: Set<String> = []

    func store(for origin: String) -> any HermesCredentialStore {
        lock.withLock {
            requested.insert(origin)
            if failing.contains(origin) { return FailingHermesCredentialStore() }
            return existing(origin)
        }
    }

    /// 記録に残さずに保存済みのキーを読む（試験の確認用）。
    func savedKey(for origin: String) async -> HermesCredential? {
        let store = lock.withLock { stores[origin] }
        return try? await store?.load()
    }

    func failSaves(for origin: String) { lock.withLock { _ = failing.insert(origin) } }

    var requestedOrigins: [String] { lock.withLock { requested.sorted() } }

    private func existing(_ origin: String) -> InMemoryHermesCredentialStore {
        if let store = stores[origin] { return store }
        let store = InMemoryHermesCredentialStore()
        stores[origin] = store
        return store
    }
}

/// 端末がロック中などで Keychain に書けない置き場。
actor FailingHermesCredentialStore: HermesCredentialStore {
    func load() throws -> HermesCredential? { nil }
    func save(_ credential: HermesCredential) throws { throw HermesCredentialStoreError.system(errSecInteractionNotAllowed) }
    func delete() throws {}
}

actor DelayedProfileStore: HermesCredentialStore {
    let gate = ConversationTestGate()
    private let fails: Bool
    private var key: HermesCredential?

    init(fails: Bool = false) { self.fails = fails }
    func load() -> HermesCredential? { key }
    func save(_ credential: HermesCredential) async throws {
        await gate.wait()
        if fails { throw HermesCredentialStoreError.invalidData }
        key = credential
    }
    func delete() { key = nil }
}
