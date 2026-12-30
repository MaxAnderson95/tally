import Foundation

/// A request that did not succeed. The message comes from the server when it sent one, and is safe to show.
public struct TallyError: LocalizedError, Equatable, Sendable {
    public let fault: Fault
    /// The HTTP status, or nil when no server answered.
    public let status: Int?

    public var code: Fault.Code { fault.code }
    public var message: String { fault.message }
    public var errorDescription: String? { fault.message }

    init(_ fault: Fault, status: Int? = nil) {
        self.fault = fault
        self.status = status
    }

    init(_ code: Fault.Code, _ message: String, status: Int? = nil) {
        self.init(Fault(code: code, message: message), status: status)
    }
}

extension Fault.Code {
    // Sent by servers.
    public static let unauthorized = Self(rawValue: "unauthorized")
    public static let codeInvalid = Self(rawValue: "code_invalid")
    public static let notFound = Self(rawValue: "not_found")
    public static let machineOffline = Self(rawValue: "machine_offline")
    public static let resetBlocked = Self(rawValue: "reset_blocked")
    public static let resetConflict = Self(rawValue: "reset_conflict")
    public static let credentialsExpired = Self(rawValue: "credentials_expired")
    public static let credentialsRejected = Self(rawValue: "credentials_rejected")

    // Made by this client.
    /// No server answered.
    public static let unreachable = Self(rawValue: "unreachable")
    /// Something answered, but not the way a Tally server does.
    public static let unexpected = Self(rawValue: "unexpected")
    public static let unsupportedServer = Self(rawValue: "unsupported_server")
    /// This Mac's own server has not made its token yet.
    public static let notStarted = Self(rawValue: "not_started")
    public static let invalidAddress = Self(rawValue: "invalid_address")
    /// The Keychain or the reset journal could not be read or written.
    public static let storage = Self(rawValue: "storage")
    /// An earlier reset of the subscription must be retried or answered first.
    public static let resetUnanswered = Self(rawValue: "reset_unanswered")
}
