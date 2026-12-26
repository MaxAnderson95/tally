import Foundation

/// One server's HTTP API, as one client. Everything it throws is a `TallyError` or a `CancellationError`.
struct API: Sendable {
    let base: URL
    let token: String?
    let session: URLSession

    /// Longer than any wait inside the server, which gives a linked machine or a provider time to answer.
    private static let timeout: TimeInterval = 60
    /// The server repeats the state every 25 seconds, so a longer silence means the connection is dead.
    private static let silence: TimeInterval = 60

    static func session(_ configuration: URLSessionConfiguration, direct: Bool) -> URLSession {
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        if direct { configuration.connectionProxyDictionary = [:] }
        return URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }

    func send<Answer: Decodable>(_ method: String, _ path: String..., body: (any Encodable & Sendable)? = nil) async throws -> Answer {
        try await send(method, path, body: body)
    }

    func send<Answer: Decodable>(_ method: String, _ path: [String], body: (any Encodable & Sendable)? = nil) async throws -> Answer {
        try decode(try await answer(method, path, body))
    }

    func run(_ method: String, _ path: String..., body: (any Encodable & Sendable)? = nil) async throws {
        _ = try await answer(method, path, body)
    }

    /// The whole state now and after every change, until the connection ends or the iteration stops.
    func states() -> AsyncThrowingStream<TallyState, any Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let task = Task {
                do {
                    let (bytes, response) = try await connect { try await session.bytes(for: request("GET", ["events"], timeout: Self.silence)) }
                    guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                        let body = try await connect { try await bytes.prefix(1 << 16).reduce(into: Data()) { $0.append($1) } }
                        throw failure(response, body)
                    }
                    var parser = EventParser()
                    try await connect {
                        for try await byte in bytes {
                            if let event = parser.consume(byte), event.name == "state" { continuation.yield(try decode(event.data)) }
                        }
                    }
                    throw unreachable("The connection ended.")
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func answer(_ method: String, _ path: [String], _ body: (any Encodable & Sendable)?) async throws -> Data {
        var request = request(method, path, timeout: Self.timeout)
        if let body {
            request.httpBody = try JSONEncoder().encode(body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await connect { try await session.data(for: request) }
        guard let status = (response as? HTTPURLResponse)?.statusCode, 200..<300 ~= status else { throw failure(response, data) }
        return data
    }

    private func request(_ method: String, _ path: [String], timeout: TimeInterval) -> URLRequest {
        let segments = path.map { $0.addingPercentEncoding(withAllowedCharacters: .pathSegment)! }
        var request = URLRequest(url: URL(string: base.absoluteString + "/api/v2/" + segments.joined(separator: "/"))!,
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = method
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        return request
    }

    private func connect<T>(_ work: () async throws -> T) async throws -> T {
        do {
            return try await work()
        } catch let error as URLError {
            if error.code == .cancelled { throw CancellationError() }
            throw unreachable(error.localizedDescription)
        }
    }

    private func unreachable(_ reason: String) -> TallyError {
        TallyError(.unreachable, "No Tally server answered at \(base.absoluteString). \(reason)")
    }

    private func failure(_ response: URLResponse, _ body: Data) -> TallyError {
        struct Refusal: Decodable { let error: Fault }
        let status = (response as? HTTPURLResponse)?.statusCode
        // A proxy in front of Tally answers with its own page.
        guard let refusal = try? JSONDecoder().decode(Refusal.self, from: body) else {
            return TallyError(.unexpected, "\(base.absoluteString) answered with status \(status ?? 0), which is not from Tally. Check the address.", status: status)
        }
        return TallyError(refusal.error, status: status)
    }

    private func decode<Answer: Decodable>(_ data: Data) throws -> Answer {
        do {
            return try JSONDecoder.tally.decode(Answer.self, from: data)
        } catch let error as TallyError {
            throw error
        } catch {
            throw TallyError(.unsupportedServer, "The answer from \(base.absoluteString) could not be read. Update Tally on both machines.", status: 200)
        }
    }
}

/// A redirect would carry the token to another address.
private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}

/// Reads server-sent events one byte at a time, because `AsyncBytes.lines` drops the blank lines that end them.
struct EventParser {
    struct Event: Equatable {
        var name = "message"
        var data = Data()
    }

    private var line = Data()
    private var event = Event()

    mutating func consume(_ byte: UInt8) -> Event? {
        guard byte == UInt8(ascii: "\n") else {
            line.append(byte)
            return nil
        }
        if line.last == UInt8(ascii: "\r") { line.removeLast() }
        defer { line.removeAll(keepingCapacity: true) }
        guard !line.isEmpty else {
            defer { event = Event() }
            return event.data.isEmpty ? nil : event
        }
        let parts = line.split(separator: UInt8(ascii: ":"), maxSplits: 1, omittingEmptySubsequences: false)
        var value = parts.count == 2 ? parts[1] : Data()
        if value.first == UInt8(ascii: " ") { value = value.dropFirst() }
        switch String(decoding: parts[0], as: UTF8.self) {
        case "event": event.name = String(decoding: value, as: UTF8.self)
        case "data":
            if !event.data.isEmpty { event.data.append(UInt8(ascii: "\n")) }
            event.data.append(value)
        default: break
        }
        return nil
    }
}

extension CharacterSet {
    fileprivate static let pathSegment = CharacterSet.alphanumerics.intersection(CharacterSet(charactersIn: "\0"..."\u{7f}"))
        .union(CharacterSet(charactersIn: "-_.~"))
}

extension JSONDecoder {
    /// Go writes RFC 3339 dates with up to nine fractional digits, or none.
    static var tally: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            if let whole = try? Date(text, strategy: .iso8601) { return whole }
            return try Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        }
        return decoder
    }
}
