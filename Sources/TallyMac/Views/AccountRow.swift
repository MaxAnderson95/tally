import SwiftUI
import TallyClient

/// An account's tile with its name over the connection it uses.
struct Identity: View {
    let subscription: Subscription
    var login: Integration?
    let label: String
    let caption: String
    var body: some View {
        HStack(spacing: 8) {
            Tile(subscription, login: login)
            VStack(alignment: .leading, spacing: 1) {
                Name(label)
                Text(caption).face(Theme.small, Theme.secondary).lineLimit(2).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// The limiting window as a figure, a meter and a time, with the lowest window below when it is another one.
struct Glance: View {
    let subscription: Subscription
    let quota: Quota
    let issue: Issue?
    var meter: CGFloat = 106
    var body: some View {
        if let reading = quota.limiting {
            let level = issue == nil ? reading.level : .old
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(reading.percent).face([.low, .risk].contains(level) ? Theme.quotaStrong : Theme.quota, level == .ok ? Theme.ink : Theme.color(for: level))
                        .fixedSize().frame(minWidth: 48, alignment: .leading)
                    Meter(reading, isOld: issue != nil).frame(width: meter)
                }
                Note("\(reading.window.label), \(issue?.inline ?? reading.time)", [.low, .risk].contains(level) ? Theme.color(for: level) : color(for: issue))
                if let second = quota.second { Note("\(second.window.label) \(second.percent) left") }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(["\(reading.window.label) \(reading.spoken)", issue?.inline, quota.second.map { "\($0.window.label) \($0.percent) left" }].compactMap(\.self).joined(separator: ", "))
        } else {
            NoFigures(subscription: subscription, issue: issue)
        }
    }
}

/// What a row says in place of its windows.
private struct NoFigures: View {
    let subscription: Subscription
    let issue: Issue?
    var body: some View {
        Text(issue?.rawValue ?? (subscription.isKey ? "Billed per token" : "No reading")).face(Theme.small, color(for: issue))
    }
}

private func color(for issue: Issue?) -> Color { issue?.needsAttention == true ? Theme.warning : Theme.secondary }

extension WindowReading {
    var spoken: String { left == nil ? "unknown, \(time)" : "\(percent) left, \(time)" }
}

/// Windows under each other: name, meter, figure and time in columns.
struct WindowLines: View {
    let readings: [WindowReading]
    var isOld = false
    /// The exact reset under each line, for the details. It needs the current time.
    var resetsAsOf: Date?
    var meter: CGFloat = 104
    var body: some View {
        VStack(alignment: .leading, spacing: resetsAsOf == nil ? 4 : 10) {
            ForEach(readings) { reading in
                let level = isOld ? .old : reading.level
                let color = level == .ok ? Theme.ink : Theme.color(for: level)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 8) {
                        Text(reading.window.label).face(Theme.small).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                        Meter(reading, isOld: isOld).frame(width: meter)
                        Text(reading.percent).face([.low, .risk].contains(level) ? Theme.lineStrong : Theme.line, color).fixedSize().frame(width: 44, alignment: .trailing)
                        Text(reading.time).face(Theme.small, [.low, .risk].contains(level) ? color : Theme.secondary).fixedSize().frame(width: 104, alignment: .trailing)
                    }
                    .frame(minHeight: 18)
                    if let now = resetsAsOf, let reset = reading.window.resetsAt { Text("Resets \(localTime(reset, now: now, sayToday: true))").face(Theme.small, Theme.secondary) }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(reading.window.label) \(reading.spoken)")
                .accessibilityValue(resetsAsOf.flatMap { now in reading.window.resetsAt.map { "Resets \(localTime($0, now: now, sayToday: true))" } } ?? "")
            }
        }
    }
}

/// One account in a list. The whole row opens it; an urgent switch sits on top as its own button.
struct AccountRow: View {
    @Environment(\.isWide) private var isWide
    @Environment(\.contentWidth) private var contentWidth
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let subscription: Subscription
    /// The kind of login the row is about, or nil when it is about the account.
    var login: Integration?
    let label: String
    let caption: String
    let quota: Quota
    var issue: Issue?
    var offer: (candidate: Candidate, machine: Machine)?
    /// Changes when another account takes this place, which the row then shows.
    var occupant = ""
    var minHeight: CGFloat = 52
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 8) {
                identity
                if isWide { wide } else { compact }
                if offer == nil || isWide {
                    Image(systemName: Theme.Symbol.next).font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.secondary).frame(width: 14)
                } else {
                    Color.clear.frame(width: 72, height: 1)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 8).frame(minHeight: minHeight)
        }
        .buttonStyle(RowStyle())
        .overlay(alignment: isWide ? .bottomLeading : .trailing) {
            if let offer {
                UseButton(login: offer.candidate.login, machine: offer.machine, kind: .offer)
                    .frame(width: isWide ? nil : 72).frame(maxWidth: isWide ? 170 : nil).fixedSize(horizontal: isWide, vertical: true)
                    .padding(.horizontal, 12).padding(.vertical, isWide ? 9 : 0)
            }
        }
        // Set at once in the replaced row, then let go, like the web app's entrance.
        .keyframeAnimator(initialValue: Entrance(), trigger: reduceMotion ? "" : occupant) { row, entrance in
            row.environment(\.entrance, entrance)
        } keyframes: { _ in
            KeyframeTrack(\.rise) {
                MoveKeyframe(5)
                LinearKeyframe(0, duration: Theme.entranceSeconds, timingCurve: Theme.entranceCurve)
            }
            KeyframeTrack(\.opacity) {
                MoveKeyframe(0.3)
                LinearKeyframe(1, duration: Theme.entranceSeconds, timingCurve: Theme.entranceCurve)
            }
            KeyframeTrack(\.reveal) {
                MoveKeyframe(0.05)
                LinearKeyframe(1, duration: Theme.revealSeconds, timingCurve: Theme.entranceCurve)
            }
        }
    }

    /// Figures and problems start where the quota column does. Only "Billed per token" sits at the end.
    private var usesColumn: Bool { quota.limiting != nil || issue != nil }

    private var identity: some View {
        VStack(alignment: .leading, spacing: 8) {
            Identity(subscription: subscription, login: login, label: label, caption: caption).modifier(Rising())
            if offer != nil, isWide { Color.clear.frame(height: Theme.controlHeight) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var compact: some View {
        Glance(subscription: subscription, quota: quota, issue: issue, meter: offer == nil ? 106 : 60).modifier(Revealing())
            .frame(width: usesColumn ? offer == nil ? 172 : 114 : nil, alignment: usesColumn ? .leading : .trailing)
    }

    private var wide: some View {
        VStack(alignment: .leading, spacing: 4) {
            if quota.overview.isEmpty {
                NoFigures(subscription: subscription, issue: issue)
            } else {
                WindowLines(readings: quota.overview, isOld: issue != nil).modifier(Revealing())
                if let issue { Text(issue.rawValue).face(Theme.small, color(for: issue)) }
            }
        }
        .frame(width: min(420, contentWidth * 0.62), alignment: .leading)
    }
}

/// How far a row is into showing its new account.
private struct Entrance {
    var rise = 0.0
    var opacity = 1.0
    var reveal = 1.0
}

private struct EntranceKey: EnvironmentKey { static let defaultValue = Entrance() }

private extension EnvironmentValues {
    var entrance: Entrance {
        get { self[EntranceKey.self] }
        set { self[EntranceKey.self] = newValue }
    }
}

private struct Rising: ViewModifier {
    @Environment(\.entrance) private var entrance
    func body(content: Content) -> some View { content.offset(y: entrance.rise).opacity(entrance.opacity) }
}

private struct Revealing: ViewModifier {
    @Environment(\.entrance) private var entrance
    func body(content: Content) -> some View {
        content.mask(alignment: .leading) { Rectangle().padding(-4).scaleEffect(x: entrance.reveal, anchor: .leading) }
    }
}

/// Switches a machine to a login, after a question when that costs money per token. Without a title it names the login,
/// on two lines where a row has little room.
struct UseButton: View {
    @Environment(Session.self) private var session
    @Environment(Navigator.self) private var navigator
    @Environment(\.isWide) private var isWide
    let login: Login
    let machine: Machine
    var kind = TallyButtonStyle.Kind.plain
    var title: String?
    var fills = false
    var body: some View {
        Button {
            if session.state?.subscription(login.subscriptionId)?.isKey == true {
                navigator.dialog = .useKey(machine.id, login.id)
            } else {
                Task { if await session.use(login, on: machine) { navigator.home() } }
            }
        } label: {
            if let title {
                Text(title)
            } else if isWide {
                Text("Use \(login.label)").truncationMode(.tail)
            } else {
                VStack(spacing: 0) {
                    Text("Use").face(Theme.small, Theme.accent)
                    Text(login.label).face(Theme.smallStrong, Theme.accent).truncationMode(.tail)
                }
                .frame(height: 36)
            }
        }
        .buttonStyle(.tally(kind, fills: fills || kind == .offer)).disabled(session.isLocked || !machine.canUse(login) || login.active)
        .help("Use \(login.label) on \(machine.name)").accessibilityLabel("Use \(login.label) on \(machine.name)")
    }
}
