import Foundation
import TallyClient

// Names, times and sentences. The connection names follow web/src/connections.ts.

extension Integration {
    static let ordered = [anthropic, openAI, openCodeGo, openCode, xAI]
    private static let names: [Integration: String] = [
        anthropic: "Claude", openAI: "ChatGPT", openCodeGo: "OpenCode Go", openCode: "OpenCode", xAI: "Grok",
    ]

    var isKnown: Bool { Self.names[self] != nil }
    var name: String { Self.names[self] ?? rawValue }

    /// The name of a login's integration. Console subscriptions and Go keys report the same provider, so a login is
    /// named after its integration even when the quota is shared.
    func connection(_ kind: Subscription.Kind?) -> String {
        if self == .openCode, kind == .subscription { return "OpenCode Console" }
        return kind == .apiKey ? "\(name) API" : name
    }
}

extension Subscription {
    /// Every connection that reaches this subscription.
    func source(_ logins: [Login]) -> String {
        if provider == Self.antigravityProvider { return "Antigravity" }
        var names: [String] = []
        for login in logins {
            let name = login.integration.connection(kind)
            if !names.contains(name) { names.append(name) }
        }
        return names.isEmpty ? provider.connection(kind) : names.joined(separator: " / ")
    }

    /// The source with the plan, unless the source already says it.
    func sourceAndPlan(_ source: String) -> String {
        plan.flatMap { source.hasSuffix($0) ? nil : "\(source) / \($0)" } ?? source
    }

    /// The line under an account's name in a list.
    func caption(label: String, source: String) -> String {
        if isQuotaOnly { return sourceAndPlan(source) }
        guard label == source, !source.hasPrefix("OpenCode"), let plan else { return source }
        return plan
    }
}

extension MachineIcon {
    /// The icons a person can choose, with their names.
    static let choices: [(icon: Self, name: String)] = [
        (laptop, "Laptop"), (desktop, "Desktop"), (mini, "Mini PC"), (workstation, "Workstation"), (server, "Server"), (cloud, "Cloud"),
    ]
}

extension Machine {
    func failoverRule(for integration: Integration) -> Failover? { failover.first { $0.integration == integration } }

    var system: String { os == "darwin" ? "macOS" : os == "linux" ? "Linux" : os }
    var facts: String {
        [name == defaultName ? "" : defaultName, system, version.isEmpty ? "" : "Tally \(version)", connection == .local ? "This server" : ""]
            .filter { !$0.isEmpty }.joined(separator: " / ")
    }
}

/// The two largest units, rounded up to a minute.
func span(from start: Date, to end: Date) -> String {
    let minutes = Int((end.timeIntervalSince(start) / 60).rounded(.up))
    if minutes <= 0 { return "now" }
    if minutes < 60 { return "\(minutes)m" }
    let hours = minutes / 60
    if hours < 24 { return minutes % 60 > 0 ? "\(hours)h \(minutes % 60)m" : "\(hours)h" }
    return hours % 24 > 0 ? "\(hours / 24)d \(hours % 24)h" : "\(hours / 24)d"
}

func age(of date: Date?, now: Date) -> String {
    guard let date else { return "No reading" }
    let minutes = Int(now.timeIntervalSince(date) / 60)
    return minutes < 1 ? "Just now" : "\(span(from: now.addingTimeInterval(-Double(minutes) * 60), to: now)) ago"
}

/// "7:15 PM" today, otherwise "Dec 28 at 7:15 PM", with the year when it is another one.
func localTime(_ date: Date, now: Date, sayToday: Bool = false, calendar: Calendar = .current) -> String {
    let time = date.formatted(date: .omitted, time: .shortened)
    if calendar.isDate(date, inSameDayAs: now) { return sayToday ? "today at \(time)" : time }
    let day = Date.FormatStyle.dateTime.month(.abbreviated).day()
    let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
    return "\(date.formatted(sameYear ? day : day.year())) at \(time)"
}

func exact(_ date: Date) -> String { date.formatted(date: .abbreviated, time: .shortened) }

extension Money {
    var text: String {
        if currency == "credits" { return "\(amount) credits" }
        return Decimal(string: amount, locale: Locale(identifier: "en_US_POSIX"))?.formatted(.currency(code: currency)) ?? "\(currency) \(amount)"
    }
}

extension Usage {
    /// What the subscription can use beyond its windows.
    var extras: [String] {
        var lines: [String] = []
        if let extra = extraUsage, extra.enabled != false {
            let used = extra.used?.text ?? (extra.enabled == true ? "on" : "unknown")
            lines.append("Extra usage \(used)" + (extra.limit.map { " of \($0.text)" } ?? ""))
        }
        if let credits { lines.append("\(credits.unlimited ? "Unlimited" : credits.balance ?? "Unknown") credits") }
        return lines
    }
}

extension ResetOperation {
    var result: String {
        switch state {
        case .pending: "The reset is on its way."
        case .confirmed: "Reset done. One credit was spent."
        case .nothingToReset: "There was nothing to reset. No credit was spent."
        case .noCredit: "There was no credit left to spend."
        case .failed: error?.message ?? "The reset failed. No credit was spent."
        default: acknowledged ? "The provider never confirmed this reset. It may have spent a credit."
            : "The provider did not confirm this reset. It may have spent a credit."
        }
    }
}

extension [ResetCredit] {
    /// A credit's title, with its ID only when another one looks the same.
    func title(of credit: ResetCredit) -> String {
        contains { $0.id != credit.id && $0.title == credit.title && $0.expiresAt == credit.expiresAt } ? "\(credit.title) (\(credit.id))" : credit.title
    }
}

extension ResetCredit {
    var expiry: String { expiresAt.map { "Expires \(exact($0))" } ?? "Expiry unknown" }
}

extension Access {
    var name: String { self == .full ? "Full access" : "Read-only" }
}

extension Failover {
    var isSleeping: Bool { settings.enabled && sleepingUntil != nil }

    func sleepSummary(now: Date) -> String? {
        guard isSleeping, let sleepingUntil else { return nil }
        return "Failover sleeping until \(localTime(sleepingUntil, now: now))"
    }
}

extension TallyState {
    /// What a rule will do, for its row. The server works out which account comes next.
    func failoverSummary(_ integration: Integration, on machine: Machine, now: Date) -> String {
        guard let rule = machine.failoverRule(for: integration), rule.settings.enabled else { return "Failover off" }
        if let sleep = rule.sleepSummary(now: now) { return sleep }
        guard let active = machine.logins.first(where: { $0.active && $0.integration == integration }) else { return "No active account" }
        if subscription(active.subscriptionId)?.isKey == true { return "Failover on" }
        let limit = "At \(percentText(rule.settings.thresholdPercent))"
        guard let next = machine.logins.first(where: { $0.id == rule.nextLoginId }) else { return "\(limit), no backup ready" }
        return "\(limit), try \(next.label)\(subscription(next.subscriptionId)?.isKey == true ? " (API)" : "")"
    }

    /// Everything the menu bar item stands for, for its tooltip and VoiceOver.
    func menuBarDescription(now: Date) -> String {
        (["Tally"] + menuBarPins.map { pinDescription($0, now: now) }).joined(separator: "\n\n")
    }

    func pinDescription(_ subscription: Subscription, now: Date) -> String {
        let logins = logins(of: subscription.id)
        var lines = ["\(subscription.name), \(subscription.source(logins.map(\.login)))"]
        if subscription.isKey {
            lines.append("Billed per token")
        } else {
            let windows = Quota(subscription, now: now).overview
            lines += windows.map { "\($0.window.label): \($0.left == nil ? "unknown" : "\($0.percent) left"), \($0.time)" }
            if windows.isEmpty { lines.append("No reading") }
            if let issue = subscription.issue { lines.append(issue.rawValue) }
        }
        if !subscription.isQuotaOnly {
            let active = logins.filter(\.login.active).map(\.machine.name)
            lines.append(active.isEmpty ? "Not active" : "In use on \(active.formatted(.list(type: .and)))")
        }
        return lines.joined(separator: "\n")
    }
}

func percentText(_ value: Double) -> String { "\(value.formatted(.number.precision(.fractionLength(0...2))))%" }
