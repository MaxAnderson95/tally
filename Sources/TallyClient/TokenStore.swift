import Foundation
import Security

/// Keeps the token for each remote server.
public protocol TokenStore: Sendable {
    func token(for server: URL) throws -> String?
    /// Saves a token, or removes the saved one when it is nil.
    func setToken(_ token: String?, for server: URL) throws
}

/// Generic passwords in the login Keychain, named after the server's address.
public struct Keychain: TokenStore {
    private let service: String

    /// - Parameter service: Usually the bundle identifier, so a development build keeps its own items.
    public init(service: String) { self.service = service }

    public func token(for server: URL) throws -> String? {
        var item: CFTypeRef?
        let query = match(server).merging([kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]) { $1 }
        switch SecItemCopyMatching(query as CFDictionary, &item) {
        case errSecSuccess: return (item as? Data).map { String(decoding: $0, as: UTF8.self) }
        case errSecItemNotFound: return nil
        case let status: throw failure("read", status)
        }
    }

    public func setToken(_ token: String?, for server: URL) throws {
        let deleted = SecItemDelete(match(server) as CFDictionary)
        guard deleted == errSecSuccess || deleted == errSecItemNotFound else { throw failure("change", deleted) }
        guard let token else { return }
        let added = SecItemAdd(match(server).merging([kSecValueData: Data(token.utf8), kSecAttrLabel: "Tally server token"]) { $1 } as CFDictionary, nil)
        guard added == errSecSuccess else { throw failure("save", added) }
    }

    private func match(_ server: URL) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: server.absoluteString]
    }

    private func failure(_ verb: String, _ status: OSStatus) -> TallyError {
        let reason = SecCopyErrorMessageString(status, nil) as String? ?? "Error \(status)."
        return TallyError(.storage, "Tally could not \(verb) its token in the Keychain. \(reason)")
    }
}
