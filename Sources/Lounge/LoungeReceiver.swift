import Foundation
import Security
import TVUIKit

public enum LoungeConnectionState: Equatable, Sendable {
    case disconnected
    case connecting
    case connected(screenName: String)
    case error(String)

    public var label: String {
        switch self {
        case .disconnected: return "Disconnected"
        case .connecting: return "Connecting…"
        case .connected(let name): return "Ready as \(name)"
        case .error(let msg): return "Error: \(msg)"
        }
    }
}

public enum LoungeError: Error, Equatable, Sendable, LocalizedError {
    case invalidResponse(Int)
    case missingHandshakeSession
    case tokenExpired
    case unknownSession
    case storageUnavailable
    case unlinkFailed
    case relinkRequired

    public var errorDescription: String? {
        switch self {
        case .invalidResponse(let code): return "Lounge HTTP \(code)"
        case .missingHandshakeSession: return "Lounge handshake missing SID or gsessionid"
        case .tokenExpired: return "Lounge token expired"
        case .unknownSession: return "Lounge session expired"
        case .storageUnavailable: return "Couldn’t access saved pairing data. Try again."
        case .unlinkFailed: return "Couldn’t erase saved pairing data. Try Unpair All Phones again."
        case .relinkRequired: return "Get a new code to link your phone again."
        }
    }
}

// MARK: - Credential Store (Keychain in production, in-memory in unit tests)

public protocol LoungeCredentialStore: Sendable {
    func loadIdentity() throws -> LoungeScreenIdentity?
    func saveIdentity(_ identity: LoungeScreenIdentity) throws
    func loadLoungeToken() throws -> String?
    func saveLoungeToken(_ token: String) throws
    func clearAll() throws
}

private extension LoungeCredentialStore {
    func loadCredentials() throws -> (LoungeScreenIdentity?, String?) {
        guard let identity = try loadIdentity() else { return (nil, nil) }
        return (identity, try loadLoungeToken())
    }
}

protocol LoungeKeychain: Sendable {
    func read(_ account: String) throws -> Data?
    func write(_ data: Data, to account: String, replacing: Bool) throws
    func delete(_ account: String) -> Bool
}

private struct SystemLoungeKeychain: LoungeKeychain {
    let service: String?

    private func baseQuery(_ account: String) throws -> [CFString: Any] {
        guard let service, !service.isEmpty else { throw LoungeError.storageUnavailable }
        return [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
        ]
    }

    func read(_ account: String) throws -> Data? {
        var query = try baseQuery(account)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw LoungeError.storageUnavailable }
        return data
    }

    func write(_ data: Data, to account: String, replacing: Bool) throws {
        var query = try baseQuery(account)
        let attrs: [CFString: Any] = [
            kSecValueData: data,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        if replacing {
            let status = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
            if status == errSecSuccess { return }
            guard status == errSecItemNotFound else { throw LoungeError.storageUnavailable }
        }
        for (key, value) in attrs { query[key] = value }
        guard SecItemAdd(query as CFDictionary, nil) == errSecSuccess else { throw LoungeError.storageUnavailable }
    }

    func delete(_ account: String) -> Bool {
        guard let query = try? baseQuery(account) else { return false }
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

#if os(macOS)
private struct LoungeSecretFiles: LoungeKeychain {
    func read(_ account: String) throws -> Data? { try TVSecretFile(account).load() }

    func write(_ data: Data, to account: String, replacing: Bool) throws {
        if !replacing, try read(account) != nil { throw LoungeError.storageUnavailable }
        try TVSecretFile(account).save(data)
    }

    func delete(_ account: String) -> Bool { (try? TVSecretFile(account).delete()) != nil }
}
#endif

public final class KeychainLoungeStore: LoungeCredentialStore, @unchecked Sendable {
    private let keychain: LoungeKeychain
    private let defaults: UserDefaults
    private let identityKey = "lounge_screen_identity_v1"
    private let tokenKey = "lounge_token"
    private let pendingUnlinkKey = "lounge_unlink_pending"

    public convenience init(
        service: String? = Bundle.main.bundleIdentifier.map { $0 + ".lounge" },
        defaultsSuiteName: String? = nil
    ) {
        #if os(macOS)
        let keychain = LoungeSecretFiles()
        #else
        let keychain = SystemLoungeKeychain(service: service)
        #endif
        self.init(keychain: keychain, defaults: defaultsSuiteName.flatMap(UserDefaults.init(suiteName:)) ?? .app)
    }

    init(keychain: LoungeKeychain, defaults: UserDefaults) {
        self.keychain = keychain
        self.defaults = defaults
    }

    public func loadIdentity() throws -> LoungeScreenIdentity? {
        // Never resume a pairing whose deletion was interrupted or denied by Keychain.
        if defaults.bool(forKey: pendingUnlinkKey) { try clearAll() }
        let saved = try keychain.read(identityKey)
        guard let data = saved ?? defaults.data(forKey: identityKey) else { return nil }
        guard let identity = try? JSONDecoder().decode(LoungeScreenIdentity.self, from: data) else {
            throw LoungeError.storageUnavailable
        }
        if saved == nil {
            // Add only: a concurrent migration must never overwrite an existing screen.
            try keychain.write(data, to: identityKey, replacing: false)
        }
        defaults.removeObject(forKey: identityKey)
        return identity
    }

    public func saveIdentity(_ identity: LoungeScreenIdentity) throws {
        try keychain.write(JSONEncoder().encode(identity), to: identityKey, replacing: true)
    }

    public func loadLoungeToken() throws -> String? {
        guard let data = try keychain.read(tokenKey) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func saveLoungeToken(_ token: String) throws {
        try keychain.write(Data(token.utf8), to: tokenKey, replacing: true)
    }

    public func clearAll() throws {
        defaults.set(true, forKey: pendingUnlinkKey)
        defaults.removeObject(forKey: identityKey)
        let identityDeleted = keychain.delete(identityKey)
        let tokenDeleted = keychain.delete(tokenKey)
        guard identityDeleted && tokenDeleted else { throw LoungeError.unlinkFailed }
        defaults.removeObject(forKey: pendingUnlinkKey)
    }
}

public final class InMemoryLoungeStore: LoungeCredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var identity: LoungeScreenIdentity?
    private var token: String?

    public init() {}

    public func loadIdentity() -> LoungeScreenIdentity? {
        lock.withLock { identity }
    }

    public func saveIdentity(_ identity: LoungeScreenIdentity) {
        lock.withLock { self.identity = identity }
    }

    public func loadLoungeToken() -> String? {
        lock.withLock { token }
    }

    public func saveLoungeToken(_ token: String) {
        lock.withLock { self.token = token }
    }

    public func clearAll() {
        lock.withLock {
            identity = nil
            token = nil
        }
    }
}

// MARK: - Streaming Long-Poll Helper (zero-buffering chunk delivery)

private final class LoungeStreamDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let onResponse: (HTTPURLResponse) -> Void
    private let onChunk: (Data) -> Void
    private let onComplete: (Error?) -> Void

    init(
        onResponse: @escaping (HTTPURLResponse) -> Void,
        onChunk: @escaping (Data) -> Void,
        onComplete: @escaping (Error?) -> Void
    ) {
        self.onResponse = onResponse
        self.onChunk = onChunk
        self.onComplete = onComplete
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if let http = response as? HTTPURLResponse {
            onResponse(http)
            if http.statusCode != 200 {
                completionHandler(.cancel)
                return
            }
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if !data.isEmpty {
            onChunk(data)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        onComplete(error)
    }
}

// MARK: - YouTube Lounge Screen Receiver

/// Manages YouTube Lounge ("Link with TV code") screen identity, Keychain `loungeToken`,
/// 12-digit pairing code retrieval, live BindChannel (`VER=8`) long-polling, inbound remote
/// command dispatch, and outbound `nowPlaying`/`onStateChange` screen reporting.
/// Independent of account sign-in.
public actor LoungeReceiver {
    private var baseURL: URL
    private let session: URLSession
    private let credentialStore: LoungeCredentialStore

    private var identity: LoungeScreenIdentity?
    private var loungeToken: String?
    private var currentPairingCode: String?
    private var state: LoungeConnectionState = .disconnected
    private var connectedRemotes: [String] = []

    // BindChannel session state
    private var sid: String?
    private var gsessionID: String?
    private var lastAID: Int = 0
    private var ridCounter: Int = Int.random(in: 10_000...89_999)
    private var ofsCounter: Int = 0
    private var listenTask: Task<Void, Never>?
    private var listenGeneration: Int = 0
    private var pendingIdentity: Task<(LoungeScreenIdentity, String), Error>?

    // Callbacks
    private var onCommand: (@Sendable (LoungeCommand) async -> Void)?
    private var onStateChange: (@Sendable (LoungeConnectionState, [String]) async -> Void)?
    private var snapshotProvider: (@Sendable () async -> LoungePlaybackSnapshot)?

    public init(
        baseURL: URL = LoungeWire.baseURL,
        session: URLSession = URLSession(configuration: .ephemeral),
        credentialStore: LoungeCredentialStore = KeychainLoungeStore()
    ) {
        self.baseURL = baseURL
        self.session = session
        self.credentialStore = credentialStore
        do {
            (self.identity, self.loungeToken) = try credentialStore.loadCredentials()
            if identity?.canReconnect == false {
                self.state = .error(LoungeError.relinkRequired.localizedDescription)
            }
        } catch {
            self.state = .error(error.localizedDescription)
        }
    }

    public func updateBaseURL(_ newBaseURL: URL) {
        baseURL = newBaseURL
    }

    public func setCommandHandler(_ handler: @escaping @Sendable (LoungeCommand) async -> Void) {
        onCommand = handler
    }

    public func setStateChangeHandler(_ handler: @escaping @Sendable (LoungeConnectionState, [String]) async -> Void) {
        onStateChange = handler
        if case .error = state { notifyStateChange() }
    }

    public func setSnapshotProvider(_ provider: @escaping @Sendable () async -> LoungePlaybackSnapshot) {
        snapshotProvider = provider
    }

    public func currentState() -> LoungeConnectionState { state }
    public func pairingCode() -> String? { currentPairingCode }
    public func remotes() -> [String] { connectedRemotes }
    public func currentIdentity() -> LoungeScreenIdentity? { identity }
    public func hasSavedIdentity() -> Bool { identity?.canReconnect == true }
    public func activeSessionIDs() -> (sid: String, gsessionID: String)? {
        guard let sid, let gsessionID else { return nil }
        return (sid, gsessionID)
    }

    /// Fetches a fresh 12-digit TV pairing code from `/pairing/get_pairing_code?ctx=pair`
    /// and ensures the BindChannel screen listener is connected so paired remotes see this TV online.
    public func requestPairingCode(screenName: String = "TV", startBindLoop: Bool = true) async throws -> String {
        let generation = listenGeneration
        updateState(.connecting)
        var (id, token) = try await ensureIdentity(screenName: screenName)

        let url = endpoint("pairing/get_pairing_code?ctx=pair")
        var lastStatus = 0
        for attempt in 0..<2 {
            try checkGeneration(generation)
            var req = URLRequest(url: url, timeoutInterval: 15)
            req.httpMethod = "POST"
            req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            req.httpBody = LoungeWire.formEncode([
                ("access_type", "permanent"),
                ("app", LoungeWire.appName),
                ("device_id", id.deviceID),
                ("lounge_token", token),
                ("qr", "1"),
                ("screen_id", id.screenID),
                ("screenId", id.screenID),
                ("screenIdSecret", id.screenIDSecret ?? ""),
                ("enforce_screen_id_secret_validation", "true"),
                ("screen_name", id.screenName),
            ])

            let (data, response) = try await session.data(for: req)
            try checkGeneration(generation)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            lastStatus = status

            if status == 401 && attempt == 0 {
                LocalDebugLog.shared.failed(.pairing, LoungeError.invalidResponse(status))
                LocalDebugLog.shared.record(.pairing, .retry)
                token = try await refreshLoungeToken(for: id)
                if let updated = identity { id = updated }
                continue
            }

            guard (200..<300).contains(status) else {
                updateState(.error("Pairing code HTTP \(status)"))
                throw LoungeError.invalidResponse(status)
            }

            let rawText = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let formatted = LoungeWire.formatPairingCode(rawText)

            if startBindLoop {
                try await startListening(screenName: id.screenName)
                try checkGeneration(generation)
            } else {
                updateState(.connected(screenName: id.screenName))
            }
            currentPairingCode = formatted
            return formatted
        }

        updateState(.error("Pairing code HTTP \(lastStatus)"))
        throw LoungeError.invalidResponse(lastStatus)
    }

    /// Establishes a live BindChannel (`VER=8`) session (POST `count=0` handshake) and begins
    /// streaming remote commands on the GET `RID=rpc` long-poll channel.
    public func startListening(screenName: String = "TV") async throws {
        if listenTask != nil, sid != nil, gsessionID != nil {
            updateState(.connected(screenName: identity?.screenName ?? screenName))
            return
        }

        let gen = listenGeneration
        updateState(.connecting)

        // Perform initial handshake synchronously so callers know the screen is online on return.
        try await performHandshake(screenName: screenName)
        try checkGeneration(gen)

        listenTask?.cancel()
        listenTask = Task { [weak self] in
            await self?.runListenLoop(generation: gen, screenName: screenName)
        }
    }

    // A stop invalidates caller-owned requests too, not just the long-poll task.
    private func checkGeneration(_ generation: Int) throws {
        try Task.checkCancellation()
        guard generation == listenGeneration else { throw CancellationError() }
    }

    /// Stops the live long-poll connection while keeping persisted screen identity so reconnecting
    /// preserves existing remote pairings.
    public func stopListening() {
        resetSession()
        updateState(.disconnected)
    }

    private func resetSession() {
        listenGeneration += 1
        pendingIdentity?.cancel()
        pendingIdentity = nil
        listenTask?.cancel()
        listenTask = nil
        sid = nil
        gsessionID = nil
        lastAID = 0
        ofsCounter = 0
        connectedRemotes.removeAll()
    }

    /// Unlinks all remotes by discarding persisted screen identity and Keychain `loungeToken`.
    @discardableResult
    public func unlinkAll() -> LoungeConnectionState {
        resetSession()
        identity = nil
        loungeToken = nil
        currentPairingCode = nil
        do {
            try credentialStore.clearAll()
            updateState(.disconnected)
        } catch {
            updateState(.error(LoungeError.unlinkFailed.localizedDescription))
        }
        return state
    }

    // MARK: - Outbound Screen Telemetry

    /// Posts a `nowPlaying` snapshot (or empty idle `nowPlaying` when `snapshot.isIdle`).
    @discardableResult
    public func postNowPlaying(_ snapshot: LoungePlaybackSnapshot) async -> Bool {
        await postScreenCommand { ofs in
            LoungeWire.nowPlayingFields(snapshot: snapshot, ofs: ofs)
        }
    }

    /// Posts an `onStateChange` playback update (play, pause, buffering, seek, ended, periodic tick).
    @discardableResult
    public func postStateChange(_ snapshot: LoungePlaybackSnapshot) async -> Bool {
        await postScreenCommand { ofs in
            LoungeWire.onStateChangeFields(snapshot: snapshot, ofs: ofs)
        }
    }

    /// Posts an `onPlaybackSpeedChanged` event.
    @discardableResult
    public func postPlaybackSpeedChanged(_ rate: Float) async -> Bool {
        await postScreenCommand { ofs in
            LoungeWire.onPlaybackSpeedChangedFields(rate: rate, ofs: ofs)
        }
    }

    /// Processes a raw BindChannel frame (used both by live long-poll and deterministic tests).
    public func ingestFrame(_ rawChunkText: String) async -> [LoungeCommand] {
        let events = LoungeWire.parseChunks(from: rawChunkText)
        return await processChunkEvents(events)
    }

    // MARK: - BindChannel Internals

    private func performHandshake(screenName: String) async throws {
        let generation = listenGeneration
        var (id, token) = try await ensureIdentity(screenName: screenName)

        for attempt in 0..<2 {
            try checkGeneration(generation)
            let rid = nextRID()
            let url = bindURL(
                identity: id,
                loungeToken: token,
                rid: String(rid)
            )
            var req = URLRequest(url: url, timeoutInterval: 15)
            req.httpMethod = "POST"
            req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            req.httpBody = Data("count=0".utf8)

            let (data, response) = try await session.data(for: req)
            try checkGeneration(generation)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0

            if status == 401 && attempt == 0 {
                LocalDebugLog.shared.failed(.handshake, LoungeError.invalidResponse(status))
                LocalDebugLog.shared.record(.handshake, .retry)
                token = try await refreshLoungeToken(for: id)
                continue
            }
            guard (200..<300).contains(status) else {
                updateState(.error("Bind handshake HTTP \(status)"))
                throw LoungeError.invalidResponse(status)
            }

            let text = String(data: data, encoding: .utf8) ?? ""
            let events = LoungeWire.parseChunks(from: text)
            guard let hs = LoungeWire.extractHandshake(from: events) else {
                updateState(.error("Invalid Lounge handshake"))
                throw LoungeError.missingHandshakeSession
            }

            self.sid = hs.sid
            self.gsessionID = hs.gsessionID
            self.lastAID = hs.maxAID
            self.ofsCounter = 0
            LocalDebugLog.shared.record(.handshake, attempt == 0 ? .succeeded : .recovered)
            updateState(.connected(screenName: id.screenName))

            // Dispatch any non-handshake initial events (e.g. loungeStatus, getNowPlaying)
            let followUp = hs.events.filter { $0.commandName != "c" && $0.commandName != "S" }
            if !followUp.isEmpty {
                _ = await processChunkEvents(followUp)
            }
            return
        }

        throw LoungeError.tokenExpired
    }

    private func runListenLoop(generation: Int, screenName: String) async {
        var backoffSeconds: Double = 0.5
        var onAcceptance: LocalDebugLog.Result? = .succeeded

        while !Task.isCancelled && listenGeneration == generation {
            do {
                if sid == nil || gsessionID == nil {
                    try await performHandshake(screenName: screenName)
                    backoffSeconds = 0.5
                }

                guard let id = identity, let token = loungeToken,
                      let currentSID = sid, let currentGSID = gsessionID else {
                    try await Task.sleep(for: .milliseconds(500))
                    continue
                }

                let url = bindURL(
                    identity: id,
                    loungeToken: token,
                    sid: currentSID,
                    gsessionID: currentGSID,
                    aid: lastAID,
                    isLongPoll: true
                )

                try await streamLongPoll(url: url, generation: generation, onAcceptance: onAcceptance)
                onAcceptance = nil
                // Clean EOF on BrowserChannel long-poll: reconnect immediately with updated AID.
                backoffSeconds = 0.5
                continue
            } catch is CancellationError {
                return
            } catch LoungeError.unknownSession {
                guard !Task.isCancelled && listenGeneration == generation else { return }
                LocalDebugLog.shared.failed(.listen, LoungeError.unknownSession)
                sid = nil
                gsessionID = nil
                lastAID = 0
                backoffSeconds = 0.5
            } catch LoungeError.tokenExpired {
                guard !Task.isCancelled && listenGeneration == generation else { return }
                LocalDebugLog.shared.failed(.listen, LoungeError.tokenExpired)
                sid = nil
                gsessionID = nil
                lastAID = 0
                // Force ensureIdentity to refresh on the next handshake, with the normal retry backoff.
                loungeToken = nil
                backoffSeconds = 0.5
            } catch {
                guard !Task.isCancelled && listenGeneration == generation else { return }
                LocalDebugLog.shared.failed(.listen, error)
                let delay = backoffSeconds
                backoffSeconds = min(10.0, backoffSeconds * 2.0)
                try? await Task.sleep(for: .milliseconds(Int(delay * 1000)))
            }
            guard !Task.isCancelled && listenGeneration == generation else { return }
            onAcceptance = .recovered
            LocalDebugLog.shared.record(.listen, .retry)
        }
    }

    private func streamLongPoll(url: URL, generation: Int, onAcceptance: LocalDebugLog.Result?) async throws {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 90

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 90
        config.timeoutIntervalForResource = 0

        let statusBox = StatusBox()

        let stream = AsyncThrowingStream<Data, Error> { continuation in
            let delegate = LoungeStreamDelegate(
                onResponse: { http in
                    statusBox.set(http.statusCode)
                    if http.statusCode == 400 || http.statusCode == 410 {
                        continuation.finish(throwing: LoungeError.unknownSession)
                    } else if http.statusCode == 401 {
                        continuation.finish(throwing: LoungeError.tokenExpired)
                    } else if http.statusCode != 200 {
                        continuation.finish(throwing: LoungeError.invalidResponse(http.statusCode))
                    } else if let onAcceptance {
                        LocalDebugLog.shared.record(.listen, onAcceptance)
                    }
                },
                onChunk: { data in
                    continuation.yield(data)
                },
                onComplete: { error in
                    if let error {
                        let ns = error as NSError
                        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled {
                            if let code = statusBox.get(), code != 200 {
                                // Already finished with typed status error in onResponse
                                return
                            }
                            continuation.finish()
                            return
                        }
                        continuation.finish(throwing: error)
                    } else {
                        continuation.finish()
                    }
                }
            )

            let streamSession = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
            let task = streamSession.dataTask(with: req)
            continuation.onTermination = { _ in
                task.cancel()
                streamSession.invalidateAndCancel()
            }
            task.resume()
        }

        var rawDataBuffer = Data()
        var textBuffer = ""

        for try await chunk in stream {
            try checkGeneration(generation)
            rawDataBuffer.append(chunk)
            if let decoded = String(data: rawDataBuffer, encoding: .utf8) {
                textBuffer.append(decoded)
                rawDataBuffer.removeAll(keepingCapacity: true)
            } else {
                // Keep incomplete trailing UTF-8 sequence in rawDataBuffer until next packet
                continue
            }

            let events = LoungeWire.consumeStreamingChunks(from: &textBuffer)
            if !events.isEmpty {
                _ = await processChunkEvents(events)
            }
        }

        try checkGeneration(generation)
        if !rawDataBuffer.isEmpty {
            textBuffer.append(String(decoding: rawDataBuffer, as: UTF8.self))
        }
        let trailing = LoungeWire.consumeStreamingChunks(from: &textBuffer)
        if !trailing.isEmpty {
            _ = await processChunkEvents(trailing)
        }
    }

    private func postScreenCommand(buildFields: (Int) -> [(String, String)]) async -> Bool {
        let generation = listenGeneration
        // Only post when we have a screen identity and active session (or active listener)
        if sid == nil || gsessionID == nil {
            guard listenTask != nil, let id = identity else { return false }
            do {
                try await performHandshake(screenName: id.screenName)
            } catch {
                LocalDebugLog.shared.failed(.handshake, error)
                return false
            }
        }

        for attempt in 0..<2 {
            guard generation == listenGeneration, let id = identity, let token = loungeToken,
                  let currentSID = sid, let currentGSID = gsessionID else {
                return false
            }

            let rid = nextRID()
            let ofs = nextOfs()
            let url = bindURL(
                identity: id,
                loungeToken: token,
                sid: currentSID,
                gsessionID: currentGSID,
                aid: lastAID,
                rid: String(rid)
            )

            var req = URLRequest(url: url, timeoutInterval: 15)
            req.httpMethod = "POST"
            req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            req.httpBody = LoungeWire.formEncode(buildFields(ofs))

            do {
                let (_, response) = try await session.data(for: req)
                try checkGeneration(generation)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if (200..<300).contains(status) {
                    if attempt > 0 { LocalDebugLog.shared.record(.screenCommand, .recovered) }
                    return true
                }
                LocalDebugLog.shared.failed(.screenCommand, LoungeError.invalidResponse(status))
                if (status == 400 || status == 401 || status == 410) && attempt == 0 {
                    LocalDebugLog.shared.record(.screenCommand, .retry)
                    if status == 401 {
                        _ = try await refreshLoungeToken(for: id)
                        try checkGeneration(generation)
                    }
                    sid = nil
                    gsessionID = nil
                    try await performHandshake(screenName: id.screenName)
                    continue
                }
                return false
            } catch {
                LocalDebugLog.shared.failed(.screenCommand, error)
                return false
            }
        }
        return false
    }

    private func processChunkEvents(_ events: [LoungeChunkEvent]) async -> [LoungeCommand] {
        let generation = listenGeneration
        var commands: [LoungeCommand] = []
        var remotesChanged = false

        for event in events {
            guard !Task.isCancelled, generation == listenGeneration else { return commands }
            if event.aid > lastAID {
                lastAID = event.aid
            }
            let cmd = LoungeWire.decodeCommand(from: event)
            switch cmd {
            case .remoteConnected(let name):
                if !connectedRemotes.contains(name) {
                    connectedRemotes.append(name)
                    remotesChanged = true
                }
            case .remoteDisconnected(let name):
                let before = connectedRemotes.count
                connectedRemotes.removeAll { $0 == name }
                if connectedRemotes.count != before {
                    remotesChanged = true
                }
            case .loungeStatus(let remoteNames):
                if connectedRemotes != remoteNames {
                    connectedRemotes = remoteNames
                    remotesChanged = true
                }
            case .noop:
                continue
            default:
                break
            }

            commands.append(cmd)

            if case .getNowPlaying = cmd, let snapshotProvider {
                let liveSnapshot = await snapshotProvider()
                guard generation == listenGeneration else { return commands }
                await postNowPlaying(liveSnapshot)
                guard generation == listenGeneration else { return commands }
            }

            if let onCommand {
                await onCommand(cmd)
            }
        }

        if remotesChanged {
            notifyStateChange()
        }
        return commands
    }

    private func nextRID() -> Int {
        ridCounter += 1
        return ridCounter
    }

    private func nextOfs() -> Int {
        let current = ofsCounter
        ofsCounter += 1
        return current
    }

    private func updateState(_ newState: LoungeConnectionState) {
        state = newState
        notifyStateChange()
    }

    private func notifyStateChange() {
        guard let onStateChange else { return }
        Task {
            await onStateChange(state, connectedRemotes)
        }
    }

    // MARK: - Identity & Keychain

    private func ensureIdentity(screenName: String) async throws -> (LoungeScreenIdentity, String) {
        if let pendingIdentity { return try await pendingIdentity.value }
        let generation = listenGeneration
        let task = Task {
            try checkGeneration(generation)
            do {
                return try await loadOrCreateIdentity(screenName: screenName, generation: generation)
            } catch {
                // URLSession may signal a cancelled request with URLError.cancelled.
                try checkGeneration(generation)
                throw error
            }
        }
        pendingIdentity = task
        defer { if generation == listenGeneration { pendingIdentity = nil } }
        return try await task.value
    }

    private func loadOrCreateIdentity(screenName: String, generation: Int) async throws -> (LoungeScreenIdentity, String) {
        if identity == nil {
            // Retry a locked Keychain or failed migration before creating a replacement screen.
            do {
                (identity, loungeToken) = try credentialStore.loadCredentials()
            } catch {
                updateState(.error(error.localizedDescription))
                throw error
            }
        }
        if let identity, identity.canReconnect {
            if let loungeToken, identity.tokenExpiresAt > Date().addingTimeInterval(120) {
                return (identity, loungeToken)
            }
            // Refresh token while keeping screenID so paired remotes stay paired.
            let refreshed = try await refreshLoungeToken(for: identity)
            try checkGeneration(generation)
            return (self.identity ?? identity, refreshed)
        }

        // A token refresh cannot add a secret to a legacy screen. Register a new pair together.
        let genURL = endpoint("pairing/generate_screen_id?enable_screen_id_secret_generation=true")
        let (idData, idResp) = try await session.data(from: genURL)
        try checkGeneration(generation)
        guard let http = idResp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: idData) as? [String: Any],
              let screenID = json["screenId"] as? String, !screenID.isEmpty,
              let secret = json["screenIdSecret"] as? String, !secret.isEmpty else {
            throw LoungeError.invalidResponse((idResp as? HTTPURLResponse)?.statusCode ?? 0)
        }

        let (token, expiresAt) = try await fetchLoungeTokenBatch(screenID: screenID)
        try checkGeneration(generation)
        let newID = LoungeScreenIdentity(
            screenID: screenID,
            screenIDSecret: secret,
            deviceID: UUID().uuidString,
            screenName: screenName,
            tokenExpiresAt: expiresAt
        )
        try saveCredentials(newID, token: token)
        return (newID, token)
    }

    private func refreshLoungeToken(for existing: LoungeScreenIdentity) async throws -> String {
        let generation = listenGeneration
        let (token, expiresAt) = try await fetchLoungeTokenBatch(screenID: existing.screenID)
        try checkGeneration(generation)
        let updated = LoungeScreenIdentity(
            screenID: existing.screenID,
            screenIDSecret: existing.screenIDSecret,
            deviceID: existing.deviceID,
            screenName: existing.screenName,
            tokenExpiresAt: expiresAt
        )
        try saveCredentials(updated, token: token)
        return token
    }

    private func saveCredentials(_ identity: LoungeScreenIdentity, token: String) throws {
        do {
            // Never advance the stored expiry before the new token is durable.
            try credentialStore.saveLoungeToken(token)
            try credentialStore.saveIdentity(identity)
        } catch {
            updateState(.error(LoungeError.storageUnavailable.localizedDescription))
            throw LoungeError.storageUnavailable
        }
        self.identity = identity
        self.loungeToken = token
    }

    private func fetchLoungeTokenBatch(screenID: String) async throws -> (token: String, expiresAt: Date) {
        let tokURL = endpoint("pairing/get_lounge_token_batch")
        var tokReq = URLRequest(url: tokURL, timeoutInterval: 15)
        tokReq.httpMethod = "POST"
        tokReq.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        tokReq.httpBody = LoungeWire.formEncode([("screen_ids", screenID)])

        let (tokData, tokResp) = try await session.data(for: tokReq)
        guard let tokHTTP = tokResp as? HTTPURLResponse, (200..<300).contains(tokHTTP.statusCode),
              let json = try? JSONSerialization.jsonObject(with: tokData) as? [String: Any],
              let screens = json["screens"] as? [[String: Any]],
              let first = screens.first,
              let token = first["loungeToken"] as? String, !token.isEmpty else {
            throw LoungeError.invalidResponse((tokResp as? HTTPURLResponse)?.statusCode ?? 0)
        }

        let expirationMs = (first["expiration"] as? Double)
            ?? (first["expiration"] as? NSNumber)?.doubleValue
            ?? ((Date().timeIntervalSince1970 + 86400 * 14) * 1000)
        return (token, Date(timeIntervalSince1970: expirationMs / 1000.0))
    }

    private func bindURL(
        identity: LoungeScreenIdentity,
        loungeToken: String,
        sid: String? = nil,
        gsessionID: String? = nil,
        aid: Int? = nil,
        rid: String? = nil,
        isLongPoll: Bool = false
    ) -> URL {
        var components = URLComponents(url: endpoint("bc/bind"), resolvingAgainstBaseURL: false)!
        components.queryItems = LoungeWire.buildBindQuery(
            identity: identity,
            loungeToken: loungeToken,
            sid: sid,
            gsessionID: gsessionID,
            aid: aid,
            rid: rid,
            isLongPoll: isLongPoll
        )
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return components.url!
    }

    private func endpoint(_ suffix: String) -> URL {
        let base = baseURL.absoluteString.hasSuffix("/") ? baseURL.absoluteString : baseURL.absoluteString + "/"
        return URL(string: base + suffix)!
    }
}

private final class StatusBox: @unchecked Sendable {
    private let lock = NSLock()
    private var code: Int?

    func set(_ value: Int) {
        lock.withLock { code = value }
    }

    func get() -> Int? {
        lock.withLock { code }
    }
}
