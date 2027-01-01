import SwiftUI
import TallyClient

/// Every machine with its failover rules, and the clients of the connected server.
struct MachinesPane: View {
    @Environment(Session.self) private var session
    @Environment(Navigator.self) private var navigator
    let state: TallyState
    @State private var clients: [Client]?
    @State private var error: String?

    var body: some View {
        PaneTitle("Machines") {
            if !session.isReadOnly {
                Button { navigator.dialog = .link } label: { Label("Link machine", systemImage: Theme.Symbol.plus) }.buttonStyle(.tally).disabled(session.isLocked)
            }
        }
        Page {
            VStack(alignment: .leading, spacing: 16) {
                if case .lost = session.tally.connection { Advice("Connection lost. Showing old readings while Tally reconnects.") }
                ForEach(state.machines) { machine in Panel { section(machine) } }
                if session.isReadOnly {
                    if session.tally.server != .local { SignOutButton().frame(maxWidth: .infinity, alignment: .trailing) }
                } else {
                    pairedClients.padding(.top, 4)
                }
            }
        }
        .task(id: Trigger(isLost: session.isLost, machines: state.machines.map(\.id), refreshes: session.refreshes, dialog: navigator.dialog)) {
            guard !session.isLost, !session.isReadOnly, navigator.dialog == nil else { return }
            do {
                clients = try await session.tally.clients()
                error = nil
            } catch is CancellationError {} catch { self.error = error.localizedDescription }
        }
    }

    /// A closed dialog may have revoked or added a client.
    private struct Trigger: Equatable { let isLost: Bool, machines: [String], refreshes: Int, dialog: Navigator.Dialog? }

    @ViewBuilder private func section(_ machine: Machine) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: Theme.Symbol.machine(machine.icon)).font(.system(size: 17, weight: .medium)).foregroundStyle(Theme.ink).frame(width: 24).accessibilityHidden(true)
                Name(machine.name, Theme.heading).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                HStack(spacing: 5) {
                    Image(systemName: machine.isOffline ? Theme.Symbol.offline : Theme.Symbol.connected).font(.system(size: 11, weight: .semibold)).accessibilityHidden(true)
                    Text(machine.isOffline ? "Offline" : "Connected")
                }
                .face(Theme.smallStrong, machine.isOffline ? Theme.secondary : Theme.remaining)
            }
            HStack(spacing: 8) {
                Note(machine.isOffline ? "\(machine.facts). Last seen: \(machine.lastSeenAt.map { age(of: $0, now: session.now) } ?? "Never")" : machine.facts)
                Spacer(minLength: 8)
                if !session.isReadOnly {
                    HStack(spacing: 0) {
                        Button("Edit") { navigator.dialog = .profile(machine.id) }.disabled(session.isLocked || machine.isOffline)
                            .accessibilityLabel("Edit the name and icon of \(machine.name)")
                        if machine.connection != .local {
                            Button("Unlink") { navigator.dialog = .unlink(machine.id) }.disabled(session.isLocked).accessibilityLabel("Unlink \(machine.name)")
                        }
                    }
                    .buttonStyle(.tally(.quiet)).fixedSize().padding(.trailing, -8)
                }
            }
            .frame(minHeight: 24)
            if let problem = machine.problem { Note(problem.message) }
            if let error = machine.openCode.error { Advice(error.message).padding(.bottom, 4) }
        }
        .padding(.horizontal, 14).padding(.top, 14).padding(.bottom, 8)
        let integrations = Integration.ordered.filter { integration in machine.logins.contains { $0.integration == integration } }
        if integrations.isEmpty {
            Hairline()
            Note("No logins reported").padding(14)
        }
        ForEach(integrations, id: \.self) { integration in
            Hairline()
            Rule(state: state, machine: machine, integration: integration)
        }
    }

    private var pairedClients: some View {
        Titled(title: "Paired clients") {
            Button("Pair a device") { navigator.dialog = .pair }.buttonStyle(.tally).disabled(session.isLocked)
        } content: {
            if let error { Advice(error) }
            if let clients {
                Panel {
                    ForEach(clients) { client in
                        if client.id != clients.first?.id { Hairline() }
                        let isThis = client.id == session.tally.client?.id
                        // A linked machine goes by the name it has now, not by the one it was linked with.
                        let name = state.machines.first { $0.id == client.machineId }?.name ?? client.name
                        SettingRow(name + (isThis ? " (this app)" : ""),
                                   note: client.access.name + (client.createdAt.map { " since \(exact($0))" } ?? "")) {
                            if !isThis {
                                Button("Revoke") { navigator.dialog = .revoke(client.id, name: name) }.buttonStyle(.tally(.destructive)).disabled(session.isLocked)
                                    .accessibilityLabel("Revoke access for \(name)")
                            } else if session.tally.server != .local {
                                SignOutButton()
                            }
                        }
                        .padding(.horizontal, 14).padding(.vertical, 8)
                    }
                    if clients.isEmpty { Note("No paired clients").padding(14) }
                }
            }
        }
    }
}

/// One failover rule: what it does now, and its editor.
private struct Rule: View {
    @Environment(Session.self) private var session
    @Environment(Navigator.self) private var navigator
    @Environment(\.contentWidth) private var contentWidth
    let state: TallyState
    let machine: Machine
    let integration: Integration
    @State private var draft: Draft?

    private struct Draft: Equatable {
        var isOn: Bool
        var limit: String
        var order: [Login.ID]

        init(_ settings: FailoverSettings?) {
            isOn = settings?.enabled ?? false
            limit = (settings?.thresholdPercent ?? 2).formatted(.number.precision(.fractionLength(0...2)).grouping(.never))
            order = settings?.loginIds ?? []
        }

        var threshold: Double? { (try? Double(limit, format: .number)).flatMap { (0...50).contains($0) ? $0 : nil } }
    }

    private var id: Slot.ID { Slot.ID(machine: machine.id, integration: integration) }
    private var isOpen: Bool { navigator.openRules.contains(id) }
    private var rule: Failover? { machine.failoverRule(for: integration) }
    private var logins: [Login] { machine.logins.filter { $0.integration == integration } }
    private func isKey(_ id: Login.ID) -> Bool { logins.first { $0.id == id }.flatMap { state.subscription($0.subscriptionId) }?.isKey == true }
    private func name(_ id: Login.ID) -> String { logins.first { $0.id == id }?.label ?? "Missing login" }

    var body: some View {
        let active = logins.first(where: \.active)
        let subscription = active.flatMap { state.subscription($0.subscriptionId) }
        let saved = Draft(rule?.settings)
        VStack(alignment: .leading, spacing: 0) {
            Button {
                navigator.openRules.formSymmetricDifference([id])
                draft = nil
            } label: {
                HStack(spacing: 8) {
                    if let subscription { Tile(subscription, login: integration) } else { Tile(provider: integration) }
                    VStack(alignment: .leading, spacing: 1) {
                        Name(active?.label ?? "No active login")
                        Text(integration.connection(subscription?.kind)).face(Theme.small, Theme.secondary)
                    }
                    Spacer(minLength: 8)
                    status(needsSignIn: active?.needsSignIn == true, isUnsaved: isOpen && draft.map { $0 != saved } == true)
                        .multilineTextAlignment(.trailing).frame(width: contentWidth * 0.4, alignment: .trailing)
                    Chevron(isOpen: isOpen)
                }
                .padding(.horizontal, 14).padding(.vertical, 8).frame(minHeight: 52)
            }
            .buttonStyle(RowStyle()).accessibilityValue(isOpen ? "Expanded" : "Collapsed").accessibilityHint("Failover for \(integration.name) on \(machine.name)")
            if isOpen { editor(Binding(get: { draft ?? saved }, set: { draft = $0 }), saved: saved, active: active) }
        }
    }

    @ViewBuilder private func status(needsSignIn: Bool, isUnsaved: Bool) -> some View {
        let summary = state.failoverSummary(integration, on: machine, now: session.now)
        if needsSignIn || rule?.problem != nil {
            let hasNoTarget = rule?.problem?.code.rawValue == "failover_no_target"
            VStack(alignment: .trailing, spacing: 1) {
                Label(needsSignIn ? "Signed out" : hasNoTarget ? "No backup ready" : "Switch failed", systemImage: Theme.Symbol.alert).face(Theme.smallStrong, Theme.warning)
                if rule?.isSleeping == true || (!needsSignIn && !hasNoTarget) { Note(summary) }
            }
        } else if isUnsaved {
            VStack(alignment: .trailing, spacing: 1) {
                if rule?.isSleeping == true { Note(summary) }
                Note("Unsaved")
            }
        } else {
            let isOn = rule?.settings.enabled == true
            Note(summary, isOn ? Theme.accent : Theme.secondary, face: isOn ? Theme.smallStrong : Theme.small)
        }
    }

    private func editor(_ draft: Binding<Draft>, saved: Draft, active: Login?) -> some View {
        let value = draft.wrappedValue
        return VStack(alignment: .leading, spacing: 10) {
            if let problem = rule?.problem { Advice(problem.message) }
            if let active, let notice = active.notice { Advice(notice, active.needsSignIn ? Theme.warning : Theme.risk) }
            if let last = rule?.last { history(last) }
            SettingRow("Automatic failover") {
                if let rule, rule.isSleeping { WakeFailoverButton(machine: machine, rule: rule) }
                Switch("Automatic failover", isOn: draft.isOn)
            }
            Hairline()
            SettingRow("Switch at", note: "0 to 50% left") {
                HStack(spacing: 6) {
                    Entry("Switch at, percent left", text: draft.limit, alignment: .trailing).frame(width: 80)
                    Text("%").face(Theme.strong)
                }
            }
            if value.threshold == nil { Note("Enter a number from 0 to 50.", Theme.warning) }
            Hairline()
            VStack(alignment: .leading, spacing: 2) {
                Text("Try in order").face(Theme.strong).accessibilityAddTraits(.isHeader)
                Note("Tally goes back up the list after a reset. Pinned threads keep their account.")
            }
            if !value.order.isEmpty {
                OrderedLogins(order: draft.order, name: name) { id in
                    isKey(id) ? "Per token" : logins.first { $0.id == id }?.needsSignIn == true ? "Signed out" : nil
                }
            }
            let rest = logins.filter { !value.order.contains($0.id) }
            if !rest.isEmpty {
                Select(label: "Add account", prompt: "Add account",
                       options: rest.map { .init(value: $0.id, title: $0.label + (isKey($0.id) ? " (billed per token)" : ""), isEnabled: !$0.needsSignIn) },
                       value: Binding(get: { "" }, set: { draft.wrappedValue.order.append($0) }))
            }
            if value.order.contains(where: isKey) { Advice("API keys bill per token when failover selects them.", Theme.risk) }
            if value.isOn, value.order.isEmpty { Note("Add an account to enable failover.") }
            Button("Save failover") {
                guard let threshold = value.threshold else { return }
                let settings = FailoverSettings(enabled: value.isOn, thresholdPercent: threshold, loginIds: value.order)
                Task {
                    if await session.perform("Failover saved", { try await session.tally.setFailover(settings, for: integration, on: machine.id) }) { self.draft = nil }
                }
            }
            .buttonStyle(.tally(.primary)).frame(maxWidth: .infinity, alignment: .trailing).disabled(value == saved || value.threshold == nil || value.isOn && value.order.isEmpty)
        }
        .disabled(!session.canChangeFailover(on: machine)).padding(14).background(Theme.raised)
    }

    private func history(_ last: Failover.Switch) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: Theme.Symbol.clock).font(.system(size: 11, weight: .medium)).accessibilityHidden(true)
                Text("Last switch \(localTime(last.at, now: session.now, sayToday: true))")
            }
            .face(Theme.small, Theme.secondary)
            HStack(spacing: 6) {
                Text(name(last.fromLoginId))
                Image(systemName: Theme.Symbol.next).font(.system(size: 10, weight: .bold)).foregroundStyle(Theme.secondary).accessibilityLabel("to")
                Text(name(last.toLoginId))
            }
            .face(Theme.strong)
            Note(last.reason)
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading).background(Theme.sheet, in: shape).overlay(shape.strokeBorder(Theme.edge))
        .accessibilityElement(children: .combine)
    }
}

/// Accounts in the order failover tries them. Rows move by dragging their handle or with their buttons.
private struct OrderedLogins: View {
    @Binding var order: [Login.ID]
    let name: (Login.ID) -> String
    let note: (Login.ID) -> String?
    @State private var drag: (id: Login.ID, offset: CGFloat)?
    private static let rowHeight: CGFloat = 38

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(order.enumerated()), id: \.element) { index, id in
                HStack(spacing: 8) {
                    HStack(spacing: 8) {
                        Text("\(index + 1)").face(Theme.small, Theme.secondary).frame(minWidth: 12, alignment: .leading)
                        Image(systemName: Theme.Symbol.grip).font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.secondary)
                        Name(name(id), Theme.strong)
                        if let note = note(id) { Text(note).face(Theme.small, Theme.secondary).lineLimit(1) }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                    .gesture(DragGesture(coordinateSpace: .global).onChanged { drag = (id, $0.translation.height) }.onEnded { value in
                        order = order.moving(index, to: min(order.count - 1, max(0, index + Int((value.translation.height / Self.rowHeight).rounded()))))
                        drag = nil
                    })
                    .accessibilityElement(children: .combine)
                    HStack(spacing: 2) {
                        IconButton(Theme.Symbol.up, "Move \(name(id)) up", size: 26) { order = order.moving(index, to: index - 1) }.disabled(index == 0)
                        IconButton(Theme.Symbol.down, "Move \(name(id)) down", size: 26) { order = order.moving(index, to: index + 1) }.disabled(index == order.count - 1)
                        IconButton(Theme.Symbol.close, "Remove \(name(id))", size: 26) { order.removeAll { $0 == id } }
                    }
                }
                .frame(height: Self.rowHeight - 1).background(drag?.id == id ? Theme.sheet : .clear)
                .overlay(alignment: .bottom) { Hairline().offset(y: 1) }.padding(.bottom, 1)
                .offset(y: drag?.id == id ? drag!.offset : 0).zIndex(drag?.id == id ? 1 : 0)
            }
        }
        .accessibilityElement(children: .contain).accessibilityLabel("Failover order")
    }
}
