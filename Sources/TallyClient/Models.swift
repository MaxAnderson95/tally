import Foundation

// The parts of api/openapi.yaml that a client uses. Unknown fields are ignored, and a value that the contract limits to
// a list is a struct instead of an enum, so an answer from a newer server still decodes.

public struct TallyState: Decodable, Equatable, Sendable {
    public static let supportedSchema = 1

    public let generatedAt: Date
    /// The machine that answered.
    public let machineId: Machine.ID
    public let machines: [Machine]
    public private(set) var subscriptions: [Subscription]
    /// The subscriptions a compact display shows, in order.
    public let pins: [Subscription.ID]

    init(generatedAt: Date, machineId: Machine.ID, machines: [Machine], subscriptions: [Subscription], pins: [Subscription.ID]) {
        (self.generatedAt, self.machineId, self.machines, self.subscriptions, self.pins) = (generatedAt, machineId, machines, subscriptions, pins)
    }

    private enum CodingKeys: CodingKey { case schemaVersion, generatedAt, machineId, machines, subscriptions, pins }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard try values.decode(Int.self, forKey: .schemaVersion) == Self.supportedSchema else {
            throw TallyError(.unsupportedServer, "This Tally server is too new for this app. Update Tally on this Mac.")
        }
        generatedAt = try values.decode(Date.self, forKey: .generatedAt)
        machineId = try values.decode(Machine.ID.self, forKey: .machineId)
        machines = try values.decode([Machine].self, forKey: .machines)
        subscriptions = try values.decode([Subscription].self, forKey: .subscriptions)
        pins = try values.decode([Subscription.ID].self, forKey: .pins)
    }

    /// The same state with every reading marked as old, for when the server no longer answers.
    public var stale: Self {
        var state = self
        for index in state.subscriptions.indices where state.subscriptions[index].kind != .apiKey { state.subscriptions[index].reading.stale = true }
        return state
    }
}

/// An error a person can act on.
public struct Fault: Codable, Equatable, Sendable {
    public let code: Code
    public let message: String

    public struct Code: RawRepresentable, Codable, Hashable, Sendable {
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
    }
}

public struct Integration: RawRepresentable, Codable, Hashable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static let anthropic = Self(rawValue: "anthropic")
    public static let openAI = Self(rawValue: "openai")
    public static let openCode = Self(rawValue: "opencode")
    public static let openCodeGo = Self(rawValue: "opencode-go")
    public static let xAI = Self(rawValue: "xai")
}

/// What kind of computer a machine is shown as.
public struct MachineIcon: RawRepresentable, Codable, Hashable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static let laptop = Self(rawValue: "laptop")
    public static let desktop = Self(rawValue: "desktop")
    public static let mini = Self(rawValue: "mini")
    public static let workstation = Self(rawValue: "workstation")
    public static let server = Self(rawValue: "server")
    public static let cloud = Self(rawValue: "cloud")
}

public struct Machine: Decodable, Identifiable, Equatable, Sendable {
    public let id: String
    /// The name a person chose, or the default one. Not unique.
    public let name: String
    public let defaultName: String
    public let icon: MachineIcon
    /// Empty, like the version, before the first contact.
    public let os: String
    public let version: String
    public let connection: Connection
    public let lastSeenAt: Date?
    /// Why a linked machine cannot be reached.
    public let problem: Fault?
    public let openCode: OpenCode
    public let logins: [Login]
    public let failover: [Failover]

    /// How the answering server reaches this machine. An offline one shows what it last reported.
    public struct Connection: RawRepresentable, Codable, Hashable, Sendable {
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
        public static let local = Self(rawValue: "local")
        public static let online = Self(rawValue: "online")
        public static let offline = Self(rawValue: "offline")
    }

    /// Whether the machine's credential database can be read. When it cannot, `logins` holds the last successful read.
    public struct OpenCode: Decodable, Equatable, Sendable {
        public let readAt: Date?
        public let error: Fault?
    }
}

public struct Login: Decodable, Identifiable, Equatable, Sendable {
    /// Unique to the machine.
    public let id: String
    public let subscriptionId: Subscription.ID
    public let integration: Integration
    public let label: String
    public let active: Bool
    /// Whether its machine holds no token for it, or the provider refuses the one it has.
    public let needsSignIn: Bool
    /// What a person must do, and on which machine, when it needs a sign-in or will need one within days.
    public let notice: String?
}

/// A thread that uses one login whichever is active, on its machine.
public struct ThreadPin: Decodable, Equatable, Sendable {
    public let sessionId: String
    public let title: String
    /// The login may no longer exist.
    public let loginId: Login.ID
    public let activeAt: Date
    public let archived: Bool
}

public struct FailoverSettings: Codable, Equatable, Sendable {
    public var enabled: Bool
    /// The remaining allowance at which an account counts as used up.
    public var thresholdPercent: Double
    /// The accounts it may switch to, best first.
    public var loginIds: [Login.ID]

    public init(enabled: Bool, thresholdPercent: Double, loginIds: [Login.ID]) {
        self.enabled = enabled
        self.thresholdPercent = thresholdPercent
        self.loginIds = loginIds
    }
}

public struct Failover: Decodable, Equatable, Sendable {
    public let integration: Integration
    public let settings: FailoverSettings
    /// When automatic switching resumes after a manual switch. Nil when awake.
    public let sleepingUntil: Date?
    /// The account it would switch to now. Nil when failover is off or sleeping, no listed account has allowance, or the active
    /// account is an API key.
    public let nextLoginId: Login.ID?
    public let last: Switch?
    /// Why a needed switch has not happened.
    public let problem: Fault?

    public struct Switch: Decodable, Equatable, Sendable {
        public let at: Date
        public let fromLoginId: Login.ID
        public let toLoginId: Login.ID
        public let reason: String
    }

    private enum CodingKeys: CodingKey { case integration, sleepingUntil, nextLoginId, last, problem }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        integration = try values.decode(Integration.self, forKey: .integration)
        settings = try FailoverSettings(from: decoder)
        sleepingUntil = try values.decodeIfPresent(Date.self, forKey: .sleepingUntil)
        nextLoginId = try values.decodeIfPresent(Login.ID.self, forKey: .nextLoginId)
        last = try values.decodeIfPresent(Switch.self, forKey: .last)
        problem = try values.decodeIfPresent(Fault.self, forKey: .problem)
    }
}

public struct Subscription: Decodable, Identifiable, Equatable, Sendable {
    /// T3 Code reports Antigravity quotas without an OpenCode login.
    public static let antigravityProvider = Integration(rawValue: "antigravity")
    public var isQuotaOnly: Bool { provider == Self.antigravityProvider }

    public let id: String
    public let provider: Integration
    public let kind: Kind
    public let name: String
    /// False until the provider has confirmed which account this is.
    public let identified: Bool
    public let plan: String?
    public let usage: Usage?
    public internal(set) var reading: Reading
    /// An index into the clients' account palette.
    public let color: Int
    /// The other subscriptions a person has marked as this account.
    public let merged: [Merged]
    public let warmup: Warmup?
    public let lastReset: ResetOperation?

    public struct Kind: RawRepresentable, Codable, Hashable, Sendable {
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
        public static let subscription = Self(rawValue: "subscription")
        public static let apiKey = Self(rawValue: "api_key")
    }

    public struct Merged: Decodable, Identifiable, Equatable, Sendable {
        public let id: Subscription.ID
        /// Empty while no machine reports this subscription.
        public let name: String
    }
}

/// How current a subscription's usage is.
public struct Reading: Decodable, Equatable, Sendable {
    public let observedAt: Date?
    public let nextAttemptAt: Date?
    public internal(set) var stale: Bool
    public let error: Fault?
}

public struct Usage: Decodable, Equatable, Sendable {
    public let windows: [QuotaWindow]
    public let extraUsage: ExtraUsage?
    public let credits: Credits?
    public let resetsAvailable: Int?

    public struct ExtraUsage: Decodable, Equatable, Sendable {
        public let enabled: Bool?
        public let used: Money?
        public let limit: Money?
    }

    public struct Credits: Decodable, Equatable, Sendable {
        public let balance: String?
        public let unlimited: Bool
    }
}

public struct Money: Decodable, Equatable, Sendable {
    /// A decimal number.
    public let amount: String
    /// An ISO 4217 code or `credits`.
    public let currency: String
}

public struct QuotaWindow: Decodable, Identifiable, Equatable, Sendable {
    public let id: String
    public let label: String
    public let scope: Scope
    /// Whether a summary should show this window.
    public let overview: Bool
    public let durationSeconds: Double?
    public let usedPercent: Double?
    public let remainingPercent: Double?
    public let resetsAt: Date?
    /// Can be newer than the subscription's reading.
    public let observedAt: Date?
    /// The reading is older than the window's reset.
    public let resetPassed: Bool
    /// When the average pace so far reaches the limit, if that is before the reset.
    public let runsOutAt: Date?

    public struct Scope: RawRepresentable, Codable, Hashable, Sendable {
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
        public static let account = Self(rawValue: "account")
        public static let model = Self(rawValue: "model")
        public static let other = Self(rawValue: "other")
    }
}

public struct WarmupSettings: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var model: String
    /// The earliest local time of day as HH:MM, or nil for any.
    public var startTime: String?

    public init(enabled: Bool, model: String, startTime: String?) {
        self.enabled = enabled
        self.model = model
        self.startTime = startTime
    }

    private enum CodingKeys: CodingKey { case enabled, model, startTime }

    // The server refuses a request that leaves a field out, so nil is sent as null.
    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(enabled, forKey: .enabled)
        try values.encode(model, forKey: .model)
        try values.encode(startTime, forKey: .startTime)
    }
}

public struct Warmup: Decodable, Equatable, Sendable {
    public let settings: WarmupSettings
    /// The one machine that sends this subscription's warm-ups.
    public let machineId: Machine.ID
    public let nextAt: Date?
    public let lastAttemptAt: Date?
    public let message: String
    /// Warm-ups stopped until a person saves them again.
    public let needsAttention: Bool

    private enum CodingKeys: CodingKey { case machineId, nextAt, lastAttemptAt, message, needsAttention }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        settings = try WarmupSettings(from: decoder)
        machineId = try values.decode(Machine.ID.self, forKey: .machineId)
        nextAt = try values.decodeIfPresent(Date.self, forKey: .nextAt)
        lastAttemptAt = try values.decodeIfPresent(Date.self, forKey: .lastAttemptAt)
        message = try values.decode(String.self, forKey: .message)
        needsAttention = try values.decode(Bool.self, forKey: .needsAttention)
    }
}

public struct Model: Decodable, Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
}

/// A banked reset the provider granted.
public struct ResetCredit: Decodable, Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let available: Bool
    public let expiresAt: Date?
}

public struct ResetOperation: Decodable, Identifiable, Equatable, Sendable {
    public let id: String
    public let machineId: Machine.ID
    public let subscriptionId: Subscription.ID
    public let creditId: ResetCredit.ID?
    public let state: State
    public let createdAt: Date
    public let updatedAt: Date
    public let acknowledged: Bool
    public let error: Fault?

    public struct State: RawRepresentable, Codable, Hashable, Sendable {
        public let rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
        public static let pending = Self(rawValue: "pending")
        public static let confirmed = Self(rawValue: "confirmed")
        public static let nothingToReset = Self(rawValue: "nothing_to_reset")
        public static let noCredit = Self(rawValue: "no_credit")
        public static let failed = Self(rawValue: "failed")
        /// The credit may have been spent. It blocks further resets until a person acknowledges it.
        public static let unknown = Self(rawValue: "unknown")
    }
}

/// What one machine's OpenCode recorded over the last 30 local days. It belongs to a provider, never to an account.
public struct Activity: Decodable, Equatable, Sendable {
    public let machineId: Machine.ID
    public let scannedAt: Date
    public let timezone: String
    /// When API prices were last read, or nil before the first read.
    public let pricesAt: Date?
    public let days: [Day]

    public struct Day: Decodable, Equatable, Sendable {
        /// A local date as YYYY-MM-DD.
        public let date: String
        public let entries: [Entry]
    }

    public struct Entry: Decodable, Equatable, Sendable {
        public let provider: Integration
        public let model: String
        public let requests: Int
        public let tokens: Tokens
        /// The priced tokens at API prices in USD, not a charge.
        public let estimatedCost: Double
        public let unpricedRequests: Int
    }

    public struct Tokens: Decodable, Equatable, Sendable {
        public let input: Double
        public let output: Double
        public let reasoning: Double
        public let cacheRead: Double
        public let cacheWrite: Double
    }
}

public struct Access: RawRepresentable, Codable, Hashable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public static let read = Self(rawValue: "read")
    public static let full = Self(rawValue: "full")
}

/// A program or person holding its own token for a server.
public struct Client: Decodable, Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let access: Access
    /// Nil for the owner, whose token the server makes itself.
    public let createdAt: Date?
    /// Set when the client is a linked server.
    public let machineId: Machine.ID?
}

public struct PairingCode: Decodable, Equatable, Sendable {
    public let code: String
    public let expiresAt: Date
}
