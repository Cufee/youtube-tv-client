import Foundation
import XCTest
@testable import YouTubeTV

final class LoungeStorageTests: XCTestCase {
    private let suite = "LoungeStorageTests.\(UUID().uuidString)"
    private lazy var defaults = UserDefaults(suiteName: suite)!
    private let keychain = FakeLoungeKeychain()
    private lazy var store = KeychainLoungeStore(keychain: keychain, defaults: defaults)
    private let legacyKey = "lounge_screen_identity_v1"
    private let identity = LoungeScreenIdentity(
        screenID: "screen", screenIDSecret: "fixture", deviceID: "device", screenName: "TV", tokenExpiresAt: .distantFuture
    )

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    func testMigrationOnlyRemovesLegacyIdentityAfterSuccessfulWriteAndRequiresRelink() async throws {
        let legacy = LoungeScreenIdentity(screenID: "old", screenIDSecret: nil, deviceID: "old", screenName: "TV", tokenExpiresAt: .distantFuture)
        let data = try JSONEncoder().encode(legacy)
        defaults.set(data, forKey: legacyKey)
        keychain.items["lounge_token"] = Data("existing".utf8)
        keychain.rejectWrites = true
        XCTAssertThrowsError(try store.loadIdentity())
        XCTAssertEqual(defaults.data(forKey: legacyKey), data)

        keychain.rejectWrites = false
        XCTAssertEqual(try store.loadIdentity(), legacy)
        XCTAssertNil(defaults.data(forKey: legacyKey))
        XCTAssertEqual(try store.loadIdentity(), legacy)
        XCTAssertEqual(try store.loadLoungeToken(), "existing")
        let receiver = LoungeReceiver(credentialStore: store)
        let canResume = await receiver.hasSavedIdentity()
        let state = await receiver.currentState()
        XCTAssertFalse(canResume)
        XCTAssertEqual(state, .error(LoungeError.relinkRequired.localizedDescription))
    }

    func testKeychainWinsOverStaleDefaultsWithoutRewritingEitherItem() throws {
        try store.saveIdentity(identity)
        XCTAssertNil(defaults.data(forKey: legacyKey))
        let stale = LoungeScreenIdentity(screenID: "old", screenIDSecret: nil, deviceID: "old", screenName: "TV", tokenExpiresAt: .distantPast)
        defaults.set(try JSONEncoder().encode(stale), forKey: legacyKey)
        keychain.rejectWrites = true
        XCTAssertEqual(try store.loadIdentity(), identity)
        XCTAssertNil(defaults.data(forKey: legacyKey))
    }

    func testFailedDeletionDisconnectsAndBlocksResumeUntilBothItemsAreGone() async throws {
        try store.saveIdentity(identity)
        try store.saveLoungeToken("existing")
        let receiver = LoungeReceiver(credentialStore: store)
        keychain.rejectIdentityDeletion = true
        let state = await receiver.unlinkAll()
        XCTAssertEqual(state, .error(LoungeError.unlinkFailed.localizedDescription))
        let saved = await receiver.hasSavedIdentity()
        XCTAssertFalse(saved)
        XCTAssertNil(try store.loadLoungeToken())
        XCTAssertThrowsError(try store.loadIdentity())

        keychain.rejectIdentityDeletion = false
        let reopened = KeychainLoungeStore(keychain: keychain, defaults: defaults)
        XCTAssertNil(try reopened.loadIdentity())
        XCTAssertTrue(keychain.items.isEmpty)
    }

    func testFailedTokenUpdateDoesNotAdvanceExpiryOrPublishAPairing() async throws {
        let expired = LoungeScreenIdentity(screenID: "screen", screenIDSecret: "fixture", deviceID: "device", screenName: "TV", tokenExpiresAt: .distantPast)
        try store.saveIdentity(expired)
        try store.saveLoungeToken("old")
        keychain.rejectWrites = true
        StubYouTubeProtocol.respond { _, _ in ["screens": [["loungeToken": "new"]]] }
        defer { StubYouTubeProtocol.reset() }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubYouTubeProtocol.self]
        let receiver = LoungeReceiver(baseURL: URL(string: "https://lounge.invalid/")!,
                                      session: URLSession(configuration: config), credentialStore: store)
        do {
            _ = try await receiver.requestPairingCode(startBindLoop: false)
            XCTFail("Pairing succeeded without saving credentials")
        } catch LoungeError.storageUnavailable {}
        let current = await receiver.currentIdentity()
        XCTAssertEqual(current, expired)
        XCTAssertEqual(try store.loadIdentity(), expired)
        XCTAssertEqual(try store.loadLoungeToken(), "old")
    }

    func testUnlinkInvalidatesInFlightCodeAndTokenRefresh() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubYouTubeProtocol.self]
        let session = URLSession(configuration: config)
        defer {
            session.invalidateAndCancel()
            StubYouTubeProtocol.reset()
        }
        for needsRefresh in [false, true] {
            let started = expectation(description: "Pending Lounge request")
            let release = DispatchSemaphore(value: 0)
            StubYouTubeProtocol.respond { path, _ in
                XCTAssertTrue(path.hasSuffix(needsRefresh ? "get_lounge_token_batch" : "get_pairing_code"))
                started.fulfill()
                _ = release.wait(timeout: .now() + 5)
                return ["screens": [["loungeToken": "late"]]]
            }
            let memory = InMemoryLoungeStore()
            memory.saveIdentity(identity)
            if !needsRefresh { memory.saveLoungeToken("existing") }
            let receiver = LoungeReceiver(baseURL: URL(string: "https://lounge.invalid/")!,
                                          session: session, credentialStore: memory)
            let request = Task { try await receiver.requestPairingCode(startBindLoop: false) }
            await fulfillment(of: [started], timeout: 3)
            await receiver.unlinkAll()
            release.signal()
            do {
                _ = try await request.value
                XCTFail("Unlinked request succeeded")
            } catch is CancellationError {}
            let code = await receiver.pairingCode()
            let state = await receiver.currentState()
            XCTAssertNil(code)
            XCTAssertNil(memory.loadIdentity())
            XCTAssertNil(memory.loadLoungeToken())
            XCTAssertEqual(state, .disconnected)
        }
    }
}

private final class FakeLoungeKeychain: LoungeKeychain, @unchecked Sendable {
    var items: [String: Data] = [:]
    var rejectWrites = false
    var rejectIdentityDeletion = false

    func read(_ account: String) -> Data? { items[account] }

    func write(_ data: Data, to account: String, replacing: Bool) throws {
        guard !rejectWrites, replacing || items[account] == nil else { throw LoungeError.storageUnavailable }
        items[account] = data
    }

    func delete(_ account: String) -> Bool {
        if rejectIdentityDeletion && account != "lounge_token" { return false }
        items.removeValue(forKey: account)
        return true
    }
}
