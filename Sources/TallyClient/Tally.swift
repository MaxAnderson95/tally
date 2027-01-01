import Foundation
import Observation

/// Everything a Tally client shows and every command it can give, through one server.
///
/// `state` is always a whole snapshot. When the connection drops, the last one stays and `connection` says so; Tally
/// reconnects on its own. A command returns once `state` shows its result, and throws a `TallyError` whose message can
/// be shown as it is, or a `CancellationError`. The server decides what a client may do; `canChange` says whether
/// asking makes sense.
@MainActor @Observable
public final class Tally {
    public enum Connection: Equatable, Sendable {
        case connecting
        case live
        /// `state` is old. Tally keeps trying to reconnect.
        case lost(TallyError)
        /// The remote server does not accept this client. Pair again, or connect to another server.
        case signedOut
    }

    /// Where a client keeps its settings and secrets. A development build must not share these with a released one.
    public struct Storage {
        let defaults: UserDefaults
        let tokens: any TokenStore
        let directory: URL

        /// - Parameter directory: Holds the reset journal.
        public init(defaults: UserDefaults, tokens: any TokenStore, directory: URL) {
            self.defaults = defaults
            self.tokens = tokens
            self.directory = directory
        }

        public static func app(bundleIdentifier: String) -> Storage {
            Storage(defaults: .standard, tokens: Keychain(service: bundleIdentifier),
                    directory: .applicationSupportDirectory.appending(path: bundleIdentifier))
        }
    }

    /// The server in use. It is remembered between launches.
    public internal(set) var server: Server
    /// The latest state, or nil before the first answer from `server`.
    public internal(set) var state: TallyState?
    public internal(set) var connection = Connection.connecting
    /// This app as the server knows it, or nil before the first answer.
    public internal(set) var client: Client?
    public var access: Access? { client?.access }
    /// Where this Mac's own server listens, whether or not it is the one in use.
    public var localAddress: URL { local.url }
    /// Whether the server is connected and lets this client change things.
    public var canChange: Bool { connection == .live && access == .full }

    private var journal: Result<ResetJournal, any Error>
    private var resetting: Set<Subscription.ID> = []

    @ObservationIgnored private let local: LocalServer
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let tokens: any TokenStore
    @ObservationIgnored private let localSession: URLSession
    @ObservationIgnored private let remoteSession: URLSession
    @ObservationIgnored private let retryDelay: (Int) -> Duration
    @ObservationIgnored private var following: Task<Void, Never>?

    private static let serverKey = "connectedServer"

    /// Uses the server of the last launch, at first `local`. Nothing is sent before `start()`.
    public convenience init(local: LocalServer, storage: Storage) {
        self.init(local: local, storage: storage, configuration: .ephemeral) { failures in .seconds(min(1 << min(failures, 5), 30)) }
    }

    init(local: LocalServer, storage: Storage, configuration: URLSessionConfiguration, retryDelay: @escaping (Int) -> Duration) {
        self.local = local
        defaults = storage.defaults
        tokens = storage.tokens
        self.retryDelay = retryDelay
        server = storage.defaults.string(forKey: Self.serverKey).flatMap(URL.init(string:)).map(Server.remote) ?? .local
        // A proxy meant for other hosts must not see requests to this Mac.
        localSession = API.session(configuration, direct: true)
        remoteSession = API.session(configuration, direct: false)
        journal = Result { try ResetJournal(file: storage.directory.appending(path: "resets.json")) }
    }

    // MARK: Connection

    /// Connects now and stays connected. Call it again to skip the wait before the next attempt, such as after the Mac
    /// wakes or its server starts.
    public func start() {
        following?.cancel()
        connection = .connecting
        following = Task { [weak self] in
            var failures = 0
            while !Task.isCancelled {
                guard let result = await self?.follow(), !Task.isCancelled else { return }
                failures = result.wasLive ? 0 : failures + 1
                guard let delay = self?.disconnected(result.error, failures: failures) else { return }
                try? await Task.sleep(for: delay)
            }
        }
    }

    /// Disconnects and keeps the last state.
    public func stop() {
        following?.cancel()
        following = nil
        connection = .connecting
    }

    /// Switches to this Mac's server, or to a remote one that this Mac has paired with.
    public func connect(to server: Server) {
        if server != self.server {
            self.server = server
            state = nil
            client = nil
            if case .remote(let url) = server {
                defaults.set(url.absoluteString, forKey: Self.serverKey)
            } else {
                defaults.removeObject(forKey: Self.serverKey)
            }
        }
        start()
    }

    /// Exchanges a code from `tally pair` for a token, saves that in the Keychain and connects to the server.
    /// - Parameter name: How the other server lists this client.
    public func pair(with server: Server, code: String, name: String) async throws {
        struct Pairing: Encodable { let code, name: String }
        struct Paired: Decodable { let token: String }
        guard case .remote(let url) = server else {
            throw TallyError(.invalidAddress, "This Mac's own server needs no code.")
        }
        let old = try? await savedToken(for: url)
        let paired: Paired = try await API(base: url, token: nil, session: remoteSession)
            .send("POST", "pair", body: Pairing(code: code.trimmingCharacters(in: .whitespacesAndNewlines), name: name))
        do {
            try await saveToken(paired.token, for: url)
        } catch {
            // Without its token the new client is useless, so the server should not list it.
            try? await API(base: url, token: paired.token, session: remoteSession).run("DELETE", "session")
            throw error
        }
        if let old { try? await API(base: url, token: old, session: remoteSession).run("DELETE", "session") }
        connect(to: server)
    }

    /// Ends this client's access to a remote server and returns to this Mac's own. This Mac forgets the token even when
    /// the server does not answer; the error then says that the server still lists this client.
    public func signOut() async throws {
        guard case .remote(let url) = server else { return }
        let api = try? await api()
        try await saveToken(nil, for: url)
        connect(to: .local)
        do {
            try await api?.run("DELETE", "session")
        } catch let error as TallyError where error.code != .unauthorized {
            throw TallyError(error.code, "This Mac is signed out, but the server still lists it. Remove it there. \(error.message)", status: error.status)
        }
    }

    // MARK: Accounts

    /// Reads usage from the providers now.
    public func refresh() async throws { try await change("POST", "refresh") }

    /// Makes a login the one OpenCode uses by default on a machine.
    public func activate(_ login: Login.ID, on machine: Machine.ID) async throws {
        try await change("POST", "machines", machine, "active", body: ["loginId": login])
    }

    /// Sets a machine's name and icon in every client. An empty name goes back to the default one.
    public func setProfile(name: String, icon: MachineIcon, of machine: Machine.ID) async throws {
        try await change("PUT", "machines", machine, "profile", body: ["name": name, "icon": icon.rawValue])
    }

    public func setFailover(_ settings: FailoverSettings, for integration: Integration, on machine: Machine.ID) async throws {
        try await change("PUT", "machines", machine, "failover", integration.rawValue, body: settings)
    }

    public func wakeFailover(for integration: Integration, on machine: Machine.ID) async throws {
        try await change("POST", "machines", machine, "failover", integration.rawValue, "wake")
    }

    public func setColor(_ color: Int, of subscription: Subscription.ID) async throws {
        try await change("PATCH", "subscriptions", subscription, body: ["color": color])
    }

    /// Marks a subscription as the same account as another one, or separates it again when `other` is nil.
    public func mark(_ subscription: Subscription.ID, sameAs other: Subscription.ID?) async throws {
        try await change("PATCH", "subscriptions", subscription, body: ["sameAs": other ?? ""])
    }

    /// Chooses the subscriptions a compact display shows, in order.
    public func setPins(_ subscriptions: [Subscription.ID]) async throws {
        try await change("PUT", "pins", body: ["subscriptionIds": subscriptions])
    }

    /// What a machine's OpenCode recorded over 30 days.
    public func activity(on machine: Machine.ID) async throws -> Activity {
        try await api().send("GET", "machines", machine, "activity")
    }

    /// The threads on a machine that are pinned to a login, archived ones included.
    public func threadPins(on machine: Machine.ID) async throws -> [ThreadPin] {
        struct Pins: Decodable { let pins: [ThreadPin] }
        let answer: Pins = try await api().send("GET", "machines", machine, "thread-pins")
        return answer.pins
    }

    // MARK: Warm-ups

    public func warmupModels(for subscription: Subscription.ID, on machine: Machine.ID) async throws -> [Model] {
        struct Models: Decodable { let models: [Model] }
        let answer: Models = try await api().send("GET", "machines", machine, "subscriptions", subscription, "models")
        return answer.models
    }

    /// Saves a subscription's warm-ups and makes `machine` the one that sends them.
    public func setWarmup(_ settings: WarmupSettings, for subscription: Subscription.ID, on machine: Machine.ID) async throws {
        try await change("PUT", "machines", machine, "subscriptions", subscription, "warmup", body: settings)
    }

    // MARK: Banked resets

    public func resetCredits(for subscription: Subscription.ID, on machine: Machine.ID) async throws -> [ResetCredit] {
        struct Credits: Decodable { let credits: [ResetCredit] }
        let answer: Credits = try await api().send("GET", "machines", machine, "subscriptions", subscription, "reset-credits")
        return answer.credits
    }

    /// Whether a reset request for this subscription is waiting for its answer now.
    public func isResetting(_ subscription: Subscription) -> Bool { !resetting.isDisjoint(with: subscription.allIDs) }

    /// An earlier request that got no answer. It may have spent a credit, so the only way on is `retryReset`.
    public func unansweredReset(for subscription: Subscription) -> ResetAttempt? {
        guard !isResetting(subscription), let attempts = try? journal.get().attempts else { return nil }
        return subscription.allIDs.lazy.compactMap { attempts[$0] }.first
    }

    /// Spends one banked reset, which cannot be undone. Call it only after a person has confirmed this credit. Without
    /// an answer the request stays in `unansweredReset`.
    @discardableResult
    public func useReset(_ credit: ResetCredit.ID, for subscription: Subscription, on machine: Machine.ID) async throws -> ResetOperation {
        guard !isResetting(subscription), unansweredReset(for: subscription) == nil else {
            throw TallyError(.resetUnanswered, "An earlier reset request has no answer yet. Try that one again first.")
        }
        return try await spend(ResetAttempt(operationId: UUID(), machineId: machine, subscriptionId: subscription.id, creditId: credit,
                                            askedThrough: state?.machineId), retry: false)
    }

    /// Repeats the unanswered request on the same machine under its first ID, so it never spends a second credit.
    @discardableResult
    public func retryReset(for subscription: Subscription) async throws -> ResetOperation {
        guard let attempt = unansweredReset(for: subscription) else {
            throw TallyError(.notFound, "There is no unanswered reset to try again.")
        }
        return try await spend(attempt, retry: true)
    }

    /// Accepts that a reset's outcome is unknown, which allows another one. It never repeats the first.
    @discardableResult
    public func acknowledge(_ reset: ResetOperation) async throws -> ResetOperation {
        try await api().send("POST", "machines", reset.machineId, "resets", reset.id, "acknowledge")
    }

    // MARK: Links and clients

    /// Links the connected server to another one, with a code from that server.
    public func link(to address: String, code: String) async throws {
        try await change("POST", "links", body: ["url": address, "code": code])
    }

    public func unlink(_ machine: Machine.ID) async throws { try await change("DELETE", "links", machine) }

    /// Creates a code that lets one other client or server pair with the connected server.
    public func pairingCode(access: Access) async throws -> PairingCode {
        try await api().send("POST", "pairing-codes", body: ["access": access])
    }

    public func clients() async throws -> [Client] {
        struct Clients: Decodable { let clients: [Client] }
        let answer: Clients = try await api().send("GET", "clients")
        return answer.clients
    }

    public func revoke(_ client: Client.ID) async throws { try await api().run("DELETE", "clients", client) }

    // MARK: -

    /// Follows the state until the connection ends.
    private func follow() async -> (wasLive: Bool, error: any Error) {
        var wasLive = false
        do {
            let api = try await api()
            let client: Client = try await api.send("GET", "session")
            try Task.checkCancellation()
            self.client = client
            for try await state in api.states() {
                try Task.checkCancellation()
                self.state = state
                if connection != .live { connection = .live }
                wasLive = true
            }
            return (wasLive, CancellationError())
        } catch {
            return (wasLive, error)
        }
    }

    /// Shows why the connection ended and returns the wait before the next attempt, or nil when trying again cannot help.
    private func disconnected(_ error: any Error, failures: Int) -> Duration? {
        var error = error as? TallyError ?? TallyError(.unreachable, "The connection to Tally ended.")
        if error.code == .unauthorized {
            guard server == .local else {
                connection = .signedOut
                return nil
            }
            error = TallyError(.unauthorized, "Another Tally server is using \(local.url.absoluteString), so this app cannot sign in to it.", status: error.status)
        }
        // The same failure again is not a change that observers need to hear about.
        if connection != .lost(error) { connection = .lost(error) }
        // The local server restarts within seconds and costs nothing to ask.
        return server == .local ? min(retryDelay(failures), .seconds(3)) : retryDelay(failures)
    }

    private func api() async throws -> API {
        switch server {
        case .local: return API(base: local.url, token: try local.token(), session: localSession)
        case .remote(let url):
            guard let token = try await savedToken(for: url) else {
                throw TallyError(.unauthorized, "This Mac is not signed in to \(url.absoluteString). Pair it first.")
            }
            return API(base: url, token: token, session: remoteSession)
        }
    }

    // The Keychain can wait for a person, so it is never asked on the main actor.
    @concurrent private func savedToken(for url: URL) async throws -> String? { try tokens.token(for: url) }
    @concurrent private func saveToken(_ token: String?, for url: URL) async throws { try tokens.setToken(token, for: url) }

    /// Sends a command that answers with the new state.
    private func change(_ method: String, _ path: String..., body: (any Encodable & Sendable)? = nil) async throws {
        let server = server
        let new: TallyState = try await api().send(method, path, body: body)
        // The stream may have shown something newer, or the client may have moved to another server.
        guard server == self.server, new.generatedAt >= state?.generatedAt ?? .distantPast else { return }
        state = new
    }

    private func spend(_ attempt: ResetAttempt, retry: Bool) async throws -> ResetOperation {
        struct Request: Encodable { let operationId, subscriptionId, creditId: String }
        let subscription = attempt.subscriptionId
        resetting.insert(subscription)
        defer { resetting.remove(subscription) }
        let api = try await api()
        try remember(attempt, for: subscription)
        do {
            let operation: ResetOperation = try await api.send("POST", "machines", attempt.machineId, "resets", body: Request(
                operationId: attempt.operationId.uuidString.lowercased(), subscriptionId: subscription, creditId: attempt.creditId))
            try? remember(nil, for: subscription)
            return operation
        } catch let error as TallyError {
            // A server without a link to the machine cannot say what happened there.
            let strangerSaysNotFound = error.code == .notFound && attempt.askedThrough != state?.machineId
            if error.rulesOut(retry: retry), !(retry && strangerSaysNotFound) { try? remember(nil, for: subscription) }
            throw error
        }
    }

    private func remember(_ attempt: ResetAttempt?, for subscription: Subscription.ID) throws {
        var updated = try journal.get()
        try updated.set(attempt, for: subscription)
        journal = .success(updated)
    }
}

extension Subscription {
    fileprivate var allIDs: [Subscription.ID] { [id] + merged.map(\.id) }
}
