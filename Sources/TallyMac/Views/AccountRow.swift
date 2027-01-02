import SwiftUI
import TallyClient

/// An account's tile with its name over the connection it uses.
struct Identity: View {
    let subscription: Subscription
    var login: Integration?
    let label: String
    let caption: String
    var use: AccountUse?
    var body: some View {
        HStack(spacing: 8) {
            Tile(subscription, login: login)
            VStack(alignment: .leading, spacing: 1) {
                NameLine(name: Name(label, Theme.account, use == nil || use == .active ? Theme.ink : Theme.secondary), use: use)
                Text(caption).face(Theme.small, Theme.secondary).lineLimit(2).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// A name with its tag beside it, or below when the name needs the whole line.
struct NameLine: View {
    let name: Name
    let use: AccountUse?
    var body: some View {
        if let use {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) { name; UseTag(use: use) }
                VStack(alignment: .leading, spacing: 2) { name; UseTag(use: use) }
            }
        } else {
            name
        }
    }
}

private extension String {
    var sentence: String { prefix(1).uppercased() + dropFirst() }
}

/// Every limit of an account, or what a row says in their place.
struct Limits: View {
    let subscription: Subscription
    let quota: Quota
    let issue: Issue?
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !quota.windows.isEmpty { WindowLines(readings: quota.windows, isOld: issue != nil) }
            if let words = issue?.rawValue ?? (subscription.isKey ? "Billed per token" : quota.windows.isEmpty ? "No reading" : nil) {
                Text(words).face(Theme.small, color(for: issue))
            }
        }
    }
}

private func color(for issue: Issue?) -> Color { issue?.needsAttention == true ? Theme.warning : Theme.secondary }

extension WindowReading {
    var spoken: String { [left == nil ? "unknown" : "\(percent) left", time, resetTime].compactMap(\.self).joined(separator: ", ") }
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
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        // Keep a model family such as Claude/GPT together when the period wraps.
                        Text(reading.window.label.replacingOccurrences(of: "/", with: "/\u{2060}"))
                            .face(Theme.small).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                        Meter(reading, isOld: isOld).frame(width: meter).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
                        Text(reading.percent).face([.low, .risk].contains(level) ? Theme.lineStrong : Theme.line, color).fixedSize().frame(width: 44, alignment: .trailing)
                        VStack(alignment: .trailing, spacing: 0) {
                            // The details give the exact reset below instead.
                            if resetsAsOf == nil, let reset = reading.resetTime { Text(reset.sentence).face(Theme.small, Theme.secondary) }
                            let isShort = reading.runsOut != nil || reading.left == 0
                            Text(reading.time.sentence).face(isShort ? Theme.smallStrong : Theme.small, isShort ? color : Theme.secondary)
                        }
                        .fixedSize().frame(width: 104, alignment: .trailing)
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

/// One account in a list. The whole row opens it; the button for another account sits on top as its own.
struct AccountRow: View {
    @Environment(\.isWide) private var isWide
    @Environment(\.contentWidth) private var contentWidth
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let subscription: Subscription
    /// The kind of login the row is about, or nil when it is about the account.
    var login: Integration?
    let label: String
    let caption: String
    let use: AccountUse?
    let quota: Quota
    var issue: Issue?
    /// Leaves room for the button that opens the chooser.
    var another: AnotherButton?
    /// Changes when another account takes this place, which the row then shows.
    var occupant = ""
    var minHeight: CGFloat = 52
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            Group { if isWide { wide } else { compact } }
                .padding(.horizontal, 12).padding(.vertical, 8).frame(minHeight: minHeight)
        }
        .buttonStyle(RowStyle())
        .overlay(alignment: isWide ? .bottomLeading : .topTrailing) {
            another.frame(width: Theme.anotherWidth).padding(.horizontal, 12).padding(.vertical, 10)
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

    private var identity: some View {
        Identity(subscription: subscription, login: login, label: label, caption: caption, use: use).modifier(Rising())
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var disclosure: some View {
        Image(systemName: Theme.Symbol.next).font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.secondary).frame(width: 14)
    }

    private var limits: some View { Limits(subscription: subscription, quota: quota, issue: issue).modifier(Revealing()) }

    /// The account over its limits, which then have the whole width.
    private var compact: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                identity
                if subscription.isKey { limits }
                if another == nil { disclosure } else { Color.clear.frame(width: Theme.anotherWidth, height: Theme.controlHeight) }
            }
            if !subscription.isKey { limits }
        }
    }

    private var wide: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 8) {
                identity
                if another != nil { Color.clear.frame(height: Theme.controlHeight) }
            }
            limits.frame(width: min(420, contentWidth * 0.62), alignment: .leading)
            disclosure
        }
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

/// Opens the list of accounts a machine could use instead.
struct AnotherButton: View {
    @Environment(Navigator.self) private var navigator
    let slot: Slot
    let focused: FocusState<Navigator.Row?>.Binding
    var body: some View {
        Button("Use another account") { navigator.open(.chooser(slot.id), from: .another(slot.id)) }
            .buttonStyle(.tally(slot.isUrgent ? .primary : .plain, fills: true)).accessibilityLabel("Use another account for \(slot.title)")
            .focused(focused, equals: .another(slot.id))
    }
}

/// Switches a machine to a login, after a question when that costs money per token.
struct UseButton: View {
    @Environment(Session.self) private var session
    @Environment(Navigator.self) private var navigator
    let login: Login
    let machine: Machine
    var kind = TallyButtonStyle.Kind.plain
    let title: String
    var fills = false
    var body: some View {
        Button(title) {
            if session.state?.subscription(login.subscriptionId)?.isKey == true {
                navigator.dialog = .useKey(machine.id, login.id)
            } else {
                Task { if await session.use(login, on: machine) { navigator.home() } }
            }
        }
        .buttonStyle(.tally(kind, fills: fills)).disabled(session.isLocked || !machine.canUse(login) || login.active)
        .help("Use \(login.label) on \(machine.name)").accessibilityLabel("Use \(login.label) on \(machine.name)")
    }
}
