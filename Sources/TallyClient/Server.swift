import Foundation

/// The server a client is connected to.
public enum Server: Hashable, Sendable {
    /// The one that runs on this Mac.
    case local
    /// Another machine's server, reached with a token from a pairing code.
    case remote(URL)

    /// Reads an address a person typed.
    public static func remote(address: String) throws -> Server {
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "/")))
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              url.host()?.isEmpty == false, url.user() == nil, url.query() == nil, url.fragment() == nil else {
            throw TallyError(.invalidAddress, "Enter the server's address, such as https://tally.example.com.")
        }
        return .remote(url)
    }
}

/// Where this Mac's own server listens and keeps its state.
public struct LocalServer: Equatable, Sendable {
    public let url: URL
    public let stateDirectory: URL

    public init(url: URL, stateDirectory: URL) {
        self.url = url
        self.stateDirectory = stateDirectory
    }

    /// The owner's token. The server writes it, readable only by this user, the first time it starts.
    func token() throws -> String {
        let text = try? String(contentsOf: stateDirectory.appending(path: "token"), encoding: .utf8)
        guard let token = text?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty else {
            throw TallyError(.notStarted, "Tally's server on this Mac has not started yet.")
        }
        return token
    }
}
