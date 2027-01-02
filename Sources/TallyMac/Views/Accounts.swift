import SwiftUI
import TallyClient

/// The account list with whatever is open on it, for the popover and the settings window.
struct Accounts: View {
    @Environment(Session.self) private var session
    @Environment(Navigator.self) private var navigator
    let state: TallyState
    @FocusState private var focused: Navigator.Row?

    var body: some View {
        ZStack(alignment: .top) {
            // The list stays in place under an open account, which keeps its scroll position.
            let isCovered = !navigator.path.isEmpty
            Page { list }
                .opacity(isCovered ? 0 : 1).disabled(isCovered).accessibilityHidden(isCovered)
            switch navigator.path.last {
            case .chooser(let id):
                if let machine = state.machine(id.machine) {
                    Page { Chooser(slot: Slot(machine, id.integration, in: state, now: session.now)) }
                }
            case .account(let id):
                if let subscription = state.subscription(id) {
                    Page { AccountDetails(state: state, subscription: subscription) }.id(id)
                }
            case nil: EmptyView()
            }
        }
        .onChange(of: navigator.path) { _, path in if path.isEmpty { focused = navigator.origin } }
        .task(id: "\(readable) \(session.isLost) \(session.refreshes)") {
            if !session.isLost { await session.followThreadPins(on: readable) }
        }
        .onChange(of: isMissing, initial: true) { _, isMissing in if isMissing { navigator.path = [] } }
    }

    /// The machines that can say which threads are pinned.
    private var readable: [Machine.ID] { state.machines.filter { !$0.isOffline }.map(\.id) }

    /// The open account or machine is gone from the state.
    private var isMissing: Bool {
        switch navigator.path.last {
        case .chooser(let id): state.machine(id.machine) == nil
        case .account(let id): state.subscription(id) == nil
        case nil: false
        }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 10) {
            if case .lost = session.tally.connection { Advice("Connection lost. Showing old readings while Tally reconnects.") }
            ForEach(state.machines) { machine in
                Panel {
                    HStack(spacing: 8) {
                        Image(systemName: Theme.Symbol.machine(machine.icon)).font(.system(size: 14, weight: .medium)).frame(width: 20).accessibilityHidden(true)
                        Name(machine.name)
                        Spacer(minLength: 8)
                        if machine.isOffline { Text("Offline").face(Theme.small, Theme.secondary) }
                    }
                    .foregroundStyle(Theme.ink).padding(.horizontal, 12).frame(height: 34).accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
                    if let error = machine.openCode.error {
                        Hairline()
                        Note(error.message, Theme.warning).padding(12)
                    }
                    ForEach(machine.logins) { login in
                        if let notice = login.notice {
                            Hairline()
                            Note(notice, login.needsSignIn ? Theme.warning : Theme.risk).padding(12)
                        }
                    }
                    let slots = Slot.active(on: machine, in: state, now: session.now)
                    if slots.isEmpty, machine.openCode.error == nil {
                        Hairline()
                        if machine.logins.isEmpty, state.subscriptions.contains(where: \.isQuotaOnly) {
                            Note("No OpenCode accounts on this machine").padding(12)
                        } else {
                            Note(machine.logins.isEmpty ? "Sign in to a provider in OpenCode, then refresh usage." : "No active accounts").padding(12)
                        }
                    }
                    ForEach(slots) { slot in
                        Hairline()
                        row(slot)
                    }
                }
            }
            let others = state.others
            if !others.isEmpty {
                Titled("Other accounts", count: others.count) {
                    Panel(isQuiet: true) {
                        ForEach(others) { subscription in
                            if subscription.id != others.first?.id { Hairline() }
                            let logins = state.logins(of: subscription.id)
                            let source = subscription.source(logins.map(\.login))
                            let pinned = logins.reduce(0) { $0 + session.pinnedThreads(to: $1.login, on: $1.machine).active.count }
                            let use = subscription.isQuotaOnly ? nil : AccountUse(isActive: false, activePins: pinned)
                            AccountRow(subscription: subscription, label: subscription.name, caption: subscription.caption(label: subscription.name, source: source),
                                       use: use, quota: Quota(subscription, now: session.now), issue: subscription.issue, minHeight: 46) {
                                navigator.open(.account(subscription.id), from: .other(subscription.id))
                            }
                            .focused($focused, equals: .other(subscription.id)).accessibilityHint("Opens the account")
                        }
                    }
                }
                .padding(.top, 8)
            }
        }
    }

    @ViewBuilder private func row(_ slot: Slot) -> some View {
        if let current = slot.current {
            let subscription = current.subscription
            AccountRow(subscription: subscription, login: slot.integration, label: current.login.label,
                       caption: subscription.caption(label: current.login.label, source: slot.integration.connection(subscription.kind)),
                       use: .active, quota: current.quota, issue: slot.issue, another: slot.alternatives.isEmpty ? nil : AnotherButton(slot: slot, focused: $focused),
                       occupant: current.login.id) {
                navigator.open(.account(subscription.id), from: .slot(slot.id))
            }
            .focused($focused, equals: .slot(slot.id)).accessibilityHint("Opens the account")
            if let rule = slot.machine.failoverRule(for: slot.integration), let sleep = rule.sleepSummary(now: session.now) {
                SettingRow(sleep) { WakeFailoverButton(machine: slot.machine, rule: rule) }
                    .padding(.horizontal, 12).padding(.bottom, 8)
            }
        }
    }
}

/// What a machine could use for one integration, best first.
struct Chooser: View {
    @Environment(Session.self) private var session
    @Environment(Navigator.self) private var navigator
    let slot: Slot

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if session.isReadOnly { Note("Read-only access") }
            if slot.machine.isOffline { Note("\(slot.machine.name) is offline.") }
            if let error = slot.machine.openCode.error { Advice(error.message) }
            let accounts = [slot.current].compactMap(\.self) + slot.alternatives.filter { !$0.subscription.isKey }
            if !accounts.isEmpty { group(accounts) }
            let keys = slot.alternatives.filter(\.subscription.isKey)
            if !keys.isEmpty { Titled("API keys bill per token") { group(keys) }.padding(.top, 8) }
        }
    }

    private func group(_ candidates: [Candidate]) -> some View {
        Panel {
            ForEach(candidates) { candidate in
                if candidate.id != candidates.first?.id { Hairline() }
                item(candidate)
            }
        }
    }

    private func item(_ candidate: Candidate) -> some View {
        let login = candidate.login, subscription = candidate.subscription
        let connection = login.integration.connection(subscription.kind)
        let isBest = candidate.id == slot.best?.id
        // Two kinds of OpenCode login share one list, so they always say which they are.
        let status = isBest ? login.integration == .openCode ? "Best available / \(connection)" : "Best available"
            : subscription.isKey || login.integration == .openCode ? connection : subscription.plan ?? ""
        let use = AccountUse(isActive: login.active, activePins: session.pinnedThreads(to: login, on: slot.machine).active.count)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Button { navigator.open(.account(subscription.id)) } label: {
                    HStack(spacing: 8) {
                        Tile(subscription, login: login.integration, size: 32)
                        VStack(alignment: .leading, spacing: 1) {
                            NameLine(name: Name(login.label), use: use == .idle ? nil : use)
                            if !status.isEmpty { Text(status).face(Theme.small, Theme.secondary).fixedSize(horizontal: false, vertical: true) }
                        }
                        Spacer(minLength: 0)
                        Image(systemName: Theme.Symbol.next).font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.secondary).frame(width: 14)
                    }
                }
                .buttonStyle(RowStyle()).accessibilityHint("Opens the account")
                if login.active {
                    EmptyView()
                } else if login.needsSignIn {
                    Text("Signed out").face(Theme.small, Theme.secondary)
                } else {
                    UseButton(login: login, machine: slot.machine, kind: isBest ? .primary : .plain, title: "Use", fills: true).frame(width: 64)
                }
            }
            if let notice = login.notice { Note(notice, login.needsSignIn ? Theme.warning : Theme.risk) }
            if !subscription.isKey {
                let readings = candidate.quota.windows
                if readings.isEmpty {
                    if subscription.reading.error == nil { Note("No reading") }
                } else {
                    WindowLines(readings: readings, isOld: login.needsSignIn || subscription.issue != nil)
                }
            }
            if subscription.reading.stale, let observed = subscription.reading.observedAt { Note("Stale: \(age(of: observed, now: session.now))") }
            Facts(subscription: subscription)
        }
        .padding(12)
    }
}

/// The reading's error, extra usage and credits.
struct Facts: View {
    let subscription: Subscription
    var body: some View {
        // The login's own notice covers a rejected one, and says where to sign in.
        if let error = subscription.reading.error, error.code != .credentialsRejected { Note(error.message, Theme.warning) }
        if let extras = subscription.usage?.extras, !extras.isEmpty { Note(extras.joined(separator: "   ")) }
    }
}
