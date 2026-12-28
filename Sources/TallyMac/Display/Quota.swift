import Foundation
import TallyClient

// Ranking and wording of quotas. It follows web/src/quota.ts and Accounts.tsx rule for rule, so both clients give the
// same advice. Change them together.

/// One window's reading at a moment.
struct WindowReading: Identifiable, Equatable {
    enum Level { case ok, risk, low, old }

    let window: QuotaWindow
    /// The percentage left, or nil when it is unknown or its reset has passed.
    let left: Double?
    let runsOut: Date?
    let level: Level
    let time: String
    /// When the window resets, for one whose `time` is about running out.
    let resetTime: String?
    let percent: String

    var id: QuotaWindow.ID { window.id }

    init(_ window: QuotaWindow, now: Date) {
        self.window = window
        let passed = window.resetPassed || window.resetsAt.map { $0 <= now } == true
        left = passed ? nil : window.remainingPercent
        runsOut = passed || left == 0 ? nil : window.runsOutAt
        level = if let left, left <= 10 { .low } else if runsOut != nil { .risk } else if left == nil { .old } else { .ok }
        time = if passed {
            "Reset passed"
        } else if let runsOut {
            runsOut <= now ? "may be out" : "out in \(span(from: now, to: runsOut))"
        } else if let resetsAt = window.resetsAt {
            "\(left == 0 ? "back" : "resets") in \(span(from: now, to: resetsAt))"
        } else {
            "Reset unknown"
        }
        resetTime = runsOut == nil ? nil : window.resetsAt.map { "resets in \(span(from: now, to: $0))" } ?? "Reset unknown"
        percent = switch left {
        case nil: "?"
        case let left? where left > 0 && left < 1: "<1%"
        case let left?: "\(Int(left))%"
        }
    }
}

/// A subscription's quota at a moment, and which part of it matters most.
struct Quota: Equatable {
    let windows: [WindowReading]
    let overview: [WindowReading]
    /// The lowest percentage left, or nil when none is known.
    let floor: Double?
    let hasForecast: Bool
    let urgent: Bool
    /// Whether every overview window has a current reading.
    let reliable: Bool

    init(_ subscription: Subscription, now: Date) {
        windows = (subscription.usage?.windows ?? []).map { WindowReading($0, now: now) }
        overview = windows.filter { $0.window.overview || $0.runsOut != nil }
        let lowest = overview.filter { $0.left != nil }.min { $0.left! < $1.left! }
        let first = overview.filter { $0.runsOut != nil }.min { $0.runsOut! < $1.runsOut! }
        floor = lowest?.left
        hasForecast = first != nil
        urgent = floor.map { $0 <= 10 } == true || first.map { $0.runsOut!.timeIntervalSince(now) <= 5 * 3600 } == true
        reliable = !subscription.reading.stale && subscription.reading.error == nil && !overview.isEmpty && overview.allSatisfy { $0.left != nil }
    }
}

/// Why a reading cannot be trusted, in the words of a row.
enum Issue: String {
    case signedOut = "Sign in to OpenCode", failed = "Reading failed", stale = "Stale reading"

    /// Whether a person may have to do something. An old reading only waits for the next one.
    var needsAttention: Bool { self != .stale }
    /// The words after a window's name.
    var inline: String { rawValue.prefix(1).lowercased() + rawValue.dropFirst() }
}

/// One machine's thread pins, grouped on refresh. Keep the cutoff in sync with web/src/threadPins.ts.
struct LoginPins: Equatable {
    static let hours = 5
    private(set) var active: [ThreadPin] = []
    private(set) var inactive: [ThreadPin] = []

    static func byLogin(_ pins: [ThreadPin], now: Date) -> [Login.ID: Self] {
        let cutoff = now.addingTimeInterval(-Double(hours) * 3600)
        var result: [Login.ID: Self] = [:]
        for pin in pins where !pin.archived && !pin.loginId.isEmpty {
            if pin.activeAt > cutoff {
                result[pin.loginId, default: Self()].active.append(pin)
            } else {
                result[pin.loginId, default: Self()].inactive.append(pin)
            }
        }
        return result
    }
}

/// Whether anything uses an account, in the words of its tag.
enum AccountUse: Equatable {
    /// A machine's active account.
    case active
    /// This many active thread pins.
    case pinned(Int)
    case idle

    init(isActive: Bool, activePins: Int) { self = isActive ? .active : activePins > 0 ? .pinned(activePins) : .idle }

    var text: String {
        switch self {
        case .active: "In use"
        case .pinned(let count): "\(count.formatted()) active \(count == 1 ? "pin" : "pins")"
        case .idle: "Not in use"
        }
    }
}

/// A login on a machine, with what is known about its account.
struct Candidate: Identifiable, Equatable {
    enum Tier: Int { case healthy, forecast, exhausted, uncertain, key }

    let login: Login
    let subscription: Subscription
    let quota: Quota
    let tier: Tier

    var id: Login.ID { login.id }

    init(_ login: Login, _ subscription: Subscription, now: Date) {
        self.login = login
        self.subscription = subscription
        quota = Quota(subscription, now: now)
        tier = if subscription.isKey {
            .key
        } else if login.needsSignIn || !quota.reliable {
            .uncertain
        } else if quota.floor == 0 {
            .exhausted
        } else {
            quota.hasForecast ? .forecast : .healthy
        }
    }

    /// Best first. API keys come last because they bill per token.
    static func ranked(_ logins: [Login], _ subscriptions: [Subscription], now: Date) -> [Candidate] {
        logins.compactMap { login in subscriptions.first { $0.id == login.subscriptionId }.map { Candidate(login, $0, now: now) } }
            .sorted {
                if $0.tier != $1.tier { return $0.tier.rawValue < $1.tier.rawValue }
                let floors = ($0.quota.floor ?? -1, $1.quota.floor ?? -1)
                return floors.0 != floors.1 ? floors.0 > floors.1 : $0.login.label.localizedCompare($1.login.label) == .orderedAscending
            }
    }
}

/// What one machine uses for one integration, and what it could use instead.
struct Slot: Identifiable, Equatable {
    struct ID: Hashable {
        let machine: Machine.ID
        let integration: Integration
    }

    let machine: Machine
    let integration: Integration
    let current: Candidate?
    let alternatives: [Candidate]
    /// The alternative to recommend, if one is usable now.
    let best: Candidate?

    var id: ID { ID(machine: machine.id, integration: integration) }

    init(_ machine: Machine, _ integration: Integration, in state: TallyState, now: Date) {
        self.machine = machine
        self.integration = integration
        let ranked = Candidate.ranked(machine.logins.filter { $0.integration == integration }, state.subscriptions, now: now)
        current = ranked.first { $0.login.active }
        alternatives = ranked.filter { !$0.login.active }
        best = alternatives.first { [.healthy, .forecast].contains($0.tier) && machine.canUse($0.login) }
    }

    /// The integrations in use on a machine, in the order every machine shares.
    static func active(on machine: Machine, in state: TallyState, now: Date) -> [Slot] {
        Integration.ordered.filter { integration in machine.logins.contains { $0.active && $0.integration == integration } }
            .map { Slot(machine, $0, in: state, now: now) }.filter { $0.current != nil }
    }

    /// Why the current reading cannot be trusted.
    var issue: Issue? { current.flatMap { $0.login.needsSignIn ? .signedOut : $0.subscription.issue } }

    /// Whether to press for a switch: only when the current account is nearly out and another clearly is not.
    var isUrgent: Bool {
        guard let current, let best, issue == nil, current.quota.urgent, !best.quota.urgent else { return false }
        return best.tier.rawValue < current.tier.rawValue
            || best.tier == current.tier && best.quota.floor ?? -1 > current.quota.floor ?? -1
    }

    /// What the slot is for, such as "Claude on Laptop".
    var title: String { "\(integration.connection(current?.subscription.kind)) on \(machine.name)" }
}

/// What the menu bar shows for a pinned account.
struct PinFigures: Equatable {
    struct Line: Equatable {
        let text: String
        let level: WindowReading.Level
        /// The window will run out before its reset.
        let warns: Bool
    }

    let lines: [Line]

    init(_ subscription: Subscription, now: Date) {
        guard !subscription.isKey else {
            lines = [Line(text: "API", level: .old, warns: false)]
            return
        }
        let uncertain = subscription.issue != nil
        let windows = Quota(subscription, now: now).windows.filter(\.window.overview)
        let shortest = windows.min { $0.window.durationSeconds ?? .infinity < $1.window.durationSeconds ?? .infinity }
        let lowest = windows.filter { $0.id != shortest?.id }.min { $0.left ?? .infinity < $1.left ?? .infinity }
        let shown = [shortest, lowest].compactMap(\.self)
        lines = shown.isEmpty ? [Line(text: "?", level: .old, warns: false)] : shown.map {
            Line(text: $0.percent, level: uncertain ? .old : $0.level, warns: !uncertain && $0.runsOut != nil)
        }
    }
}

extension Subscription {
    var isKey: Bool { kind == .apiKey }
    /// Whether its first reading is still on the way.
    var isLoading: Bool { !isKey && reading.observedAt == nil && reading.error == nil && usage?.windows.isEmpty != false }
    /// Why the reading cannot be trusted.
    var issue: Issue? { reading.error != nil ? .failed : reading.stale ? .stale : nil }
}

extension Machine {
    var isOffline: Bool { connection == .offline }
    func canUse(_ login: Login) -> Bool { !isOffline && openCode.error == nil && !login.needsSignIn }
}

extension TallyState {
    func subscription(_ id: Subscription.ID) -> Subscription? { subscriptions.first { $0.id == id } }
    func machine(_ id: Machine.ID) -> Machine? { machines.first { $0.id == id } }

    /// The accounts the menu bar shows, in order. None until the first of them has something to show.
    var menuBarPins: [Subscription] {
        let pinned = pins.compactMap(subscription)
        return pinned.allSatisfy(\.isLoading) ? [] : pinned
    }

    /// Every login of a subscription, with its machine.
    func logins(of id: Subscription.ID) -> [(machine: Machine, login: Login)] {
        machines.flatMap { machine in machine.logins.filter { $0.subscriptionId == id }.map { (machine, $0) } }
    }

    /// Whose mark a subscription carries. A Console login reads Go quotas under the general OpenCode mark.
    func artwork(of id: Subscription.ID) -> Integration? {
        guard let provider = subscription(id)?.provider else { return nil }
        let logins = logins(of: id)
        return provider == .openCodeGo && !logins.isEmpty && logins.allSatisfy { $0.login.integration == .openCode } ? .openCode : provider
    }

    /// The machines that can act for a subscription now.
    func senders(of id: Subscription.ID) -> [Machine] {
        machines.filter { machine in machine.logins.contains { $0.subscriptionId == id && machine.canUse($0) } }
    }

    /// The subscriptions that no machine uses.
    var others: [Subscription] {
        let active = Set(machines.flatMap(\.logins).filter(\.active).map(\.subscriptionId))
        return subscriptions.filter { !active.contains($0.id) }
    }
}
