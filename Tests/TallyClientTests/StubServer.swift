import Foundation
import Synchronization
@testable import TallyClient

/// A made-up server at its own host name, so tests can run side by side. It answers through `URLSession` itself.
final class StubServer: Sendable {
    struct Request: Sendable {
        let method: String
        let path: String
        let token: String?
        let body: [String: String?]
    }

    typealias Answer = @Sendable (Request, Exchange) -> Void

    let url: URL
    private let state: Mutex<(requests: [Request], answer: Answer)>
    private static let servers = Mutex<[String: StubServer]>([:])

    init(answer: @escaping Answer) {
        url = URL(string: "http://\(UUID().uuidString.lowercased()).test")!
        state = Mutex(([], answer))
        Self.servers.withLock { $0[url.host()!] = self }
    }

    var requests: [Request] { state.withLock { $0.requests } }
    func answer(with answer: @escaping Answer) { state.withLock { $0.answer = answer } }

    static var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Exchange.self]
        return configuration
    }

    fileprivate static func handle(_ exchange: Exchange) {
        let request = exchange.request
        guard let server = servers.withLock({ $0[request.url!.host()!] }) else { return exchange.fail(.cannotConnectToHost) }
        let seen = Request(method: request.httpMethod!, path: request.url!.path().replacing("/api/v2/", with: ""),
                           token: request.value(forHTTPHeaderField: "Authorization")?.replacing("Bearer ", with: ""),
                           body: (try? JSONDecoder().decode([String: String?].self, from: exchange.body)) ?? [:])
        let answer = server.state.withLock { state in
            state.requests.append(seen)
            return state.answer
        }
        answer(seen, exchange)
    }
}

final class Exchange: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { StubServer.handle(self) }
    override func stopLoading() {}

    var body: Data {
        guard let stream = request.httpBodyStream else { return request.httpBody ?? Data() }
        stream.open()
        defer { stream.close() }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { data.append(contentsOf: buffer.prefix(count)) }
        return data
    }

    func respond(_ status: Int = 200, _ body: String) {
        open(status)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        end()
    }

    func refuse(_ status: Int, _ code: String, _ message: String = "No.") {
        respond(status, #"{"error":{"code":"\#(code)","message":"\#(message)"}}"#)
    }

    func open(_ status: Int = 200) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/event-stream"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    }

    func event(_ state: String) { client?.urlProtocol(self, didLoad: Data("event: state\ndata: \(state)\n\n".utf8)) }
    func end() { client?.urlProtocolDidFinishLoading(self) }
    func fail(_ code: URLError.Code) { client?.urlProtocol(self, didFailWithError: URLError(code)) }
}

/// Lets a test keep an exchange in a mutex. Swift 6.3 refuses to store the exchange itself.
struct Held: @unchecked Sendable {
    let exchange: Exchange
}

/// Tokens in memory. Tests must not touch the Keychain.
final class MemoryTokens: TokenStore {
    private let tokens = Mutex<[URL: String]>([:])
    func token(for server: URL) -> String? { tokens.withLock { $0[server] } }
    func setToken(_ token: String?, for server: URL) { tokens.withLock { $0[server] = token } }
}

/// A state with one machine, as the server at second `at` would send it.
func state(at second: Int, machine: String = "mac") -> String {
    let date = "2026-12-25T10:00:\(String(format: "%02d", second))Z"
    return #"{"schemaVersion":1,"generatedAt":"\#(date)","machineId":"\#(machine)","machines":[],"subscriptions":[],"pins":["second-\#(second)"]}"#
}

func session(_ access: String = "full") -> String {
    #"{"id":"client_1","name":"Mac","access":"\#(access)","createdAt":"2026-12-25T10:00:00Z","machineId":null}"#
}

@MainActor
final class Harness {
    let server: StubServer
    let tokens = MemoryTokens()
    let directory = URL.temporaryDirectory.appending(path: "tally-tests-\(UUID().uuidString)")

    /// - Parameter answer: Answers every request except `session`, which gives full access.
    init(answer: @escaping StubServer.Answer = { _, exchange in exchange.fail(.cannotConnectToHost) }) throws {
        server = StubServer(answer: answer)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("owner-token\n".utf8).write(to: directory.appending(path: "token"))
    }

    func tally() -> Tally {
        Tally(local: LocalServer(url: server.url, stateDirectory: directory),
              storage: .init(defaults: UserDefaults(suiteName: directory.appending(path: "defaults").path())!, tokens: tokens, directory: directory),
              configuration: StubServer.configuration, retryDelay: { _ in .milliseconds(10) })
    }

    func cleanUp() { try? FileManager.default.removeItem(at: directory) }
}

@MainActor
func eventually(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<500 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
    return condition()
}
