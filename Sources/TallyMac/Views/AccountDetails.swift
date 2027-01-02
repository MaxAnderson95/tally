import SwiftUI
import TallyClient

/// Everything about one account, and every control it has.
struct AccountDetails: View {
    @Environment(Session.self) private var session
    @Environment(Navigator.self) private var navigator
    @Environment(\.isWide) private var isWide
    let state: TallyState
    let subscription: Subscription

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if case .lost = session.tally.connection { Advice("Connection lost. Showing old readings while Tally reconnects.") }
            Panel { reading.padding(14) }
            if !subscription.isQuotaOnly {
                let logins = state.logins(of: subscription.id)
                Panel { places(logins) }
                pinnedThreads(logins)
                if subscription.kind == .subscription, subscription.provider == .openAI {
                    Panel { BankedResets(state: state, subscription: subscription).padding(14) }
                }
            }
            Panel { looks }
            if !subscription.isQuotaOnly {
                if subscription.kind == .subscription {
                    Panel { Disclosure(title: "Warm-ups: \(subscription.warmup?.settings.enabled == true ? "on" : "off")") { Warmups(state: state, subscription: subscription) } }
                }
                let matches = state.subscriptions.filter { $0.id != subscription.id && $0.provider == subscription.provider && $0.kind == subscription.kind }
                if !matches.isEmpty || !subscription.merged.isEmpty {
                    Panel { Disclosure(title: "Same account") { SameAccount(state: state, subscription: subscription, matches: matches) } }
                }
            }
        }
    }

    @ViewBuilder private var reading: some View {
        let quota = Quota(subscription, now: session.now)
        VStack(alignment: .leading, spacing: 12) {
            if subscription.isKey {
                Text("Billed per token").face(Theme.body)
            } else if quota.windows.isEmpty {
                Text(subscription.issue?.rawValue ?? "No reading").face(Theme.body, Theme.secondary)
            } else {
                WindowLines(readings: quota.windows, isOld: subscription.issue != nil, resetsAsOf: session.now, meter: isWide ? 160 : 104)
            }
            Facts(subscription: subscription)
            if subscription.isQuotaOnly { Note("Cached usage from T3 Code") }
            let reading = subscription.reading
            if let observed = reading.observedAt { Note("\(reading.stale ? "Stale. Updated" : "Updated") \(localTime(observed, now: session.now))") }
            if reading.stale || reading.error != nil, let next = reading.nextAttemptAt { Note("Next attempt: \(localTime(next, now: session.now))") }
        }
        .textSelection(.enabled)
    }

    private func places(_ logins: [(machine: Machine, login: Login)]) -> some View {
        let source = subscription.source(logins.map(\.login))
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(logins, id: \.login.id) { machine, login in
                if login.id != logins.first?.login.id { Hairline() }
                let connection = login.integration.connection(subscription.kind)
                let facts = [source == connection ? nil : connection, login.label == subscription.name ? nil : login.label,
                             machine.isOffline ? "Offline" : login.needsSignIn && login.notice == nil ? "Signed out" : nil].compactMap(\.self)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 10) {
                        Image(systemName: Theme.Symbol.machine(machine.icon)).font(.system(size: 14, weight: .medium)).foregroundStyle(Theme.ink).frame(width: 20).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 1) {
                            Name(machine.name, Theme.strong)
                            if !facts.isEmpty { Note(facts.joined(separator: ", ")) }
                        }
                        Spacer(minLength: 8)
                        if login.active {
                            Label("In use", systemImage: Theme.Symbol.check).face(Theme.strong).accessibilityLabel("In use on \(machine.name)")
                        } else {
                            UseButton(login: login, machine: machine, title: "Use on \(machine.name)")
                        }
                    }
                    if let notice = login.notice { Note(notice, login.needsSignIn ? Theme.warning : Theme.risk).padding(.leading, 30) }
                }
                .padding(.horizontal, 14).padding(.vertical, 7).frame(minHeight: 44)
            }
        }
    }

    @ViewBuilder private func pinnedThreads(_ logins: [(machine: Machine, login: Login)]) -> some View {
        let groups = logins.map { (machine: $0.machine, pins: session.pinnedThreads(to: $0.login, on: $0.machine)) }
        let inactive = groups.reduce(0) { $0 + $1.pins.inactive.count }
        let hasActive = groups.contains(where: { !$0.pins.active.isEmpty })
        if inactive > 0 || hasActive {
            Panel {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Pinned threads").face(Theme.strong).accessibilityAddTraits(.isHeader)
                        Note(hasActive ? "Active in the last \(LoginPins.hours) hours" : "No activity in the last \(LoginPins.hours) hours")
                    }
                    ThreadRows(groups: groups, section: \.active)
                }
                .padding(14)
                if inactive > 0 {
                    Hairline()
                    Disclosure(title: "Inactive (\(inactive.formatted()))") {
                        ThreadRows(groups: groups, section: \.inactive)
                    }
                }
            }
        }
    }

    private var looks: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingRow("Color") {
                HStack(spacing: 2) {
                    ForEach(Theme.identities.indices, id: \.self) { index in
                        ColorChoice(index: index, isSelected: subscription.color == index) {
                            Task { await session.perform("Identity color saved") { try await session.tally.setColor(index, of: subscription.id) } }
                        }
                    }
                }
                // The circles end where the switch below does, not their larger targets.
                .padding(.trailing, -6)
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            Hairline()
            let position = state.pins.firstIndex(of: subscription.id)
            SettingRow("Pin to menu bar") {
                Switch("Pin to menu bar", isOn: .command(position != nil) { _ in Task { await session.togglePin(subscription.id) } })
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            if let position, state.pins.count > 1 {
                Hairline()
                SettingRow("Place in menu bar", note: "\(position + 1) of \(state.pins.count)") {
                    HStack(spacing: 4) {
                        IconButton(Theme.Symbol.back, "Move \(subscription.name) left") { Task { await session.movePin(subscription.id, by: -1) } }.disabled(position == 0)
                        IconButton(Theme.Symbol.next, "Move \(subscription.name) right") { Task { await session.movePin(subscription.id, by: 1) } }
                            .disabled(position == state.pins.count - 1)
                    }
                    .padding(.trailing, -10)
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
            }
        }
        .disabled(session.isLocked)
    }
}

/// Combine machines only for the visible section, so a closed disclosure never builds the inactive list.
private struct ThreadRows: View {
    @Environment(Session.self) private var session
    let groups: [(machine: Machine, pins: LoginPins)]
    let section: KeyPath<LoginPins, [ThreadPin]>

    var body: some View {
        let rows = groups.flatMap { machine, pins in
            pins[keyPath: section].map { (id: [machine.id, $0.loginId, $0.sessionId], machine: machine.name, pin: $0) }
        }.sorted { $0.pin.activeAt > $1.pin.activeAt }
        ForEach(rows, id: \.id) { row in
            let title = row.pin.title.isEmpty ? row.pin.sessionId : row.pin.title
            let activity = age(of: row.pin.activeAt, now: session.now)
            VStack(alignment: .leading, spacing: 2) {
                Note(title, Theme.ink, face: Theme.body)
                Note("\(row.machine) · \(activity)").monospacedDigit().help(exact(row.pin.activeAt))
            }
            .textSelection(.enabled).accessibilityElement(children: .ignore).accessibilityLabel("\(title), \(row.machine), \(activity)")
        }
    }
}

private struct ColorChoice: View {
    let index: Int
    let isSelected: Bool
    let choose: () -> Void
    var body: some View {
        let identity = Theme.identities[index]
        Button(action: choose) {
            Circle().fill(identity.color).frame(width: 24, height: 24)
                .overlay { if isSelected { Image(systemName: Theme.Symbol.check).font(.system(size: 11, weight: .bold)).foregroundStyle(Theme.sheet) } }
                .overlay { if isSelected { Circle().strokeBorder(identity.color, lineWidth: 2).padding(-4) } }
                .frame(width: 36, height: 36).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(identity.name).accessibilityLabel(identity.name).accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct BankedResets: View {
    @Environment(Session.self) private var session
    @Environment(Navigator.self) private var navigator
    let state: TallyState
    let subscription: Subscription
    @State private var credits: [ResetCredit]?

    var body: some View {
        let last = subscription.lastReset
        let senders = state.senders(of: subscription.id)
        VStack(alignment: .leading, spacing: 12) {
            SettingRow("Banked resets") {
                if canShow, let sender = senders.first {
                    Button(title) {
                        Task { await session.perform { credits = try await session.tally.resetCredits(for: subscription.id, on: sender.id) } }
                    }
                    .buttonStyle(.tally).disabled(session.isLocked)
                }
            }
            if let last { Note("\(last.result) \(exact(last.updatedAt))") }
            if isUnderway {
                if last?.state != .pending { Note("The reset is on its way.") }
            } else if let last, isUnclear {
                Button("Acknowledge unknown outcome") {
                    Task { await session.perform { try await session.tally.acknowledge(last) } }
                }
                .buttonStyle(.tally).disabled(session.isLocked || state.machine(last.machineId)?.isOffline != false)
            } else if let attempt = session.tally.unansweredReset(for: subscription) {
                Advice("No answer for the previous reset. Retrying may spend this credit if the first request never arrived.")
                Button("Retry same reset") { navigator.dialog = .spendReset(subscription.id, credit: nil) }
                    .buttonStyle(.tally).disabled(session.isLocked || !senders.contains { $0.id == attempt.machineId })
            } else if let sender = senders.first {
                if let credits {
                    if credits.isEmpty { Note("No credits available") }
                    ForEach(credits) { credit in
                        SettingRow(credits.title(of: credit), note: credit.expiry) {
                            Button(credit.available ? "Use reset" : "Unavailable") {
                                navigator.dialog = .spendReset(subscription.id, credit: .init(id: credit.id, machine: sender.id, title: credits.title(of: credit), expiry: credit.expiry))
                            }
                            .buttonStyle(.tally).disabled(session.isLocked || !credit.available)
                        }
                    }
                }
            } else {
                Note("Connect a signed-in machine to see credits.")
            }
        }
        // A spent credit must not stay in the list.
        .onChange(of: last?.updatedAt) { credits = nil }
    }

    private var isUnderway: Bool { session.tally.isResetting(subscription) || subscription.lastReset?.state == .pending }
    private var isUnclear: Bool { subscription.lastReset.map { $0.state == .unknown && !$0.acknowledged } == true }
    /// An earlier reset has to be settled before the next one.
    private var canShow: Bool { !isUnderway && !isUnclear && session.tally.unansweredReset(for: subscription) == nil }

    private var title: String {
        guard credits == nil else { return "Refresh banked resets" }
        return switch subscription.usage?.resetsAvailable {
        case nil: "Show banked resets"
        case 1: "Show 1 banked reset"
        case let count?: "Show \(count) banked resets"
        }
    }
}

private struct Warmups: View {
    @Environment(Session.self) private var session
    let state: TallyState
    let subscription: Subscription
    @State private var sender = ""
    @State private var model = ""
    @State private var startTime: String?
    @State private var models: [Model]?
    @State private var error: String?

    var body: some View {
        let warmup = subscription.warmup
        let isOn = warmup?.settings.enabled == true
        let senders = state.senders(of: subscription.id)
        let isAvailable = senders.contains { $0.id == sender }
        // Only the machine that sends them now can hand them over.
        let isBlocked = isOn && !senders.contains { $0.id == warmup?.machineId }
        let chosen = models?.first { $0.id == model } ?? models?.first
        Group {
            Note("A small message starts the next 5-hour window as soon as the last one ends.")
            if let warmup {
                VStack(alignment: .leading, spacing: 2) {
                    Note("\(state.machine(warmup.machineId)?.name ?? "Unknown machine"): \(warmup.message)", warmup.needsAttention ? Theme.warning : Theme.secondary)
                    if let last = warmup.lastAttemptAt { Note("Last attempt: \(exact(last))") }
                    if let next = warmup.nextAt { Note("Next: \(exact(next))") }
                }
            }
            if isBlocked { Note("Reconnect the sending machine to edit warm-ups.") }
            Labeled("Sending machine") {
                Select(label: "Sending machine", prompt: "Unavailable", options: senders.map { .init(value: $0.id, title: $0.name) }, value: $sender, fills: true)
            }
            Labeled("Model") {
                Select(label: "Model", prompt: isAvailable && error == nil && models == nil ? "Loading…" : "No models available",
                       options: (models ?? []).map { .init(value: $0.id, title: $0.name) }, value: Binding(get: { chosen?.id ?? "" }, set: { model = $0 }), fills: true)
                    .disabled(chosen == nil)
            }
            if let error { Note(error, Theme.warning) }
            SettingRow("Earliest time", note: "On the sending machine’s clock") {
                HStack(spacing: 8) {
                    if let startTime {
                        TimeEntry("Earliest time", date: Binding(get: { TimeOfDay.date(startTime) }, set: { self.startTime = TimeOfDay.text($0) }))
                        Button("Any time") { self.startTime = nil }.buttonStyle(.tally)
                    } else {
                        Text("Any time").face(Theme.body, Theme.secondary)
                        Button("Set time") { startTime = "07:00" }.buttonStyle(.tally)
                    }
                }
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                if let warmup, isOn {
                    Button("Turn off") {
                        var off = warmup.settings
                        off.enabled = false
                        Task { await session.perform("Warm-ups off") { try await session.tally.setWarmup(off, for: subscription.id, on: warmup.machineId) } }
                    }
                    .buttonStyle(.tally).disabled(session.isLocked || isBlocked)
                }
                Button(isOn ? "Save warm-ups" : "Turn on warm-ups") {
                    guard let chosen else { return }
                    let settings = WarmupSettings(enabled: true, model: chosen.id, startTime: startTime)
                    Task { await session.perform("Warm-ups saved") { try await session.tally.setWarmup(settings, for: subscription.id, on: sender) } }
                }
                .buttonStyle(.tally(.primary)).disabled(session.isLocked || isBlocked || !isAvailable || chosen == nil)
            }
        }
        .onAppear {
            sender = warmup?.machineId ?? senders.first?.id ?? ""
            model = warmup?.settings.model ?? ""
            startTime = warmup?.settings.startTime
        }
        .task(id: "\(sender) \(isAvailable) \(session.refreshes)") {
            models = nil
            error = nil
            guard isAvailable else { return }
            do { models = try await session.tally.warmupModels(for: subscription.id, on: sender) } catch is CancellationError {} catch { self.error = error.localizedDescription }
        }
    }
}

/// A time of day as the server writes it, HH:MM.
enum TimeOfDay {
    // A day without a change to or from daylight saving, so every hour exists.
    private static let day = DateComponents(year: 2026, month: 1, day: 1)

    static func date(_ text: String) -> Date {
        let parts = text.split(separator: ":").compactMap { Int($0) }
        var components = day
        (components.hour, components.minute) = (parts.first ?? 0, parts.count > 1 ? parts[1] : 0)
        return Calendar.current.date(from: components) ?? .now
    }

    static func text(_ date: Date) -> String {
        let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
    }
}

private struct SameAccount: View {
    @Environment(Session.self) private var session
    @Environment(Navigator.self) private var navigator
    let state: TallyState
    let subscription: Subscription
    let matches: [Subscription]
    @State private var target = ""

    var body: some View {
        ForEach(subscription.merged) { merged in
            SettingRow(merged.name.isEmpty ? merged.id : merged.name) {
                Button("Separate") { Task { await session.perform("Accounts separated") { try await session.tally.mark(merged.id, sameAs: nil) } } }
                    .buttonStyle(.tally).disabled(session.isLocked)
            }
        }
        if !matches.isEmpty {
            Labeled("Show this account together with") {
                Select(label: "Show this account together with", prompt: "Choose another account", options: matches.map { match in
                    .init(value: match.id, title: "\(match.name) (\(state.logins(of: match.id).map(\.machine.name).joined(separator: ", ")))")
                }, value: $target, fills: true)
            }
            HStack {
                Spacer(minLength: 0)
                Button("Mark as same account") {
                    Task { if await session.perform("Accounts combined", { try await session.tally.mark(subscription.id, sameAs: target) }) { navigator.home() } }
                }
                .buttonStyle(.tally).disabled(session.isLocked || !matches.contains { $0.id == target })
            }
        }
    }
}
