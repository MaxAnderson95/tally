import SwiftUI
import TallyClient

/// One question or form. The popover shows it on top of its content, the settings window as an attached sheet.
struct DialogView: View {
    @Environment(Session.self) private var session
    @Environment(Navigator.self) private var navigator
    let dialog: Navigator.Dialog

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch dialog {
            case .useKey(let machine, let login): useKey(machine, login)
            case .spendReset(let subscription, let credit): spendReset(subscription, credit)
            case .profile(let id): if let machine = session.state?.machine(id) { ProfileForm(machine) }
            case .unlink(let machine): unlink(machine)
            case .revoke(let client, let name): revoke(client, name)
            case .link: LinkForm(kind: .machine)
            case .connect: LinkForm(kind: .server)
            case .pair: PairForm()
            }
            if let notice = session.notice, notice.isError { Advice(notice.message) }
        }
        .padding(20).frame(maxWidth: .infinity, alignment: .leading).background(Theme.sheet)
        .accessibilityElement(children: .contain).accessibilityAddTraits(.isModal)
        .onAppear { session.notice = nil }
    }

    /// As tall as its text needs at the width of a sheet.
    func asSheet() -> some View { frame(width: Theme.sheetWidth).fixedSize(horizontal: false, vertical: true) }

    @ViewBuilder private func useKey(_ machineID: Machine.ID, _ loginID: Login.ID) -> some View {
        if let machine = session.state?.machine(machineID), let login = machine.logins.first(where: { $0.id == loginID }) {
            DialogText(title: "Use \(login.label) on \(machine.name)?",
                       text: "\(login.integration.name) will bill every request using this API key per token. Pinned threads keep their account.")
            DialogButtons {
                Button("Use API key") { Task { if await session.use(login, on: machine) { navigator.home() } } }
                    .buttonStyle(.tally(.primary)).disabled(session.isLocked || !machine.canUse(login) || login.active)
            }
        }
    }

    @ViewBuilder private func spendReset(_ id: Subscription.ID, _ credit: Navigator.ResetChoice?) -> some View {
        if let subscription = session.state?.subscription(id) {
            DialogText(title: "Spend a reset for \(subscription.name)?",
                       text: "\(credit?.title ?? "Previously selected credit"). \(credit?.expiry ?? "Expiry unknown").")
            Note("This spends one banked reset to restore eligible ChatGPT limits. You can’t undo it.", face: Theme.body)
            DialogButtons {
                Button("Spend one reset") {
                    Task {
                        var result: ResetOperation?
                        await session.perform(result?.result) {
                            result = if let credit {
                                try await session.tally.useReset(credit.id, for: subscription, on: credit.machine)
                            } else {
                                try await session.tally.retryReset(for: subscription)
                            }
                        }
                        // Whatever happened, the account now says what to do next. This question must not be asked twice.
                        navigator.dialog = nil
                    }
                }
                .buttonStyle(.tally(.primary)).disabled(session.isLocked || session.tally.isResetting(subscription))
            }
        }
    }

    @ViewBuilder private func unlink(_ id: Machine.ID) -> some View {
        let name = session.state?.machine(id)?.name ?? "this machine"
        DialogText(title: "Unlink \(name)?", text: "This stops sharing readings and commands with \(name). A new pairing code is required to reconnect.")
        DialogButtons {
            Button("Unlink machine") {
                Task { if await session.perform("Machine unlinked", { try await session.tally.unlink(id) }) { navigator.dialog = nil } }
            }
            .buttonStyle(.tally(.destructive)).disabled(session.isLocked)
        }
    }

    @ViewBuilder private func revoke(_ id: Client.ID, _ name: String) -> some View {
        DialogText(title: "Revoke access for \(name)?", text: "This client will need another code to connect.")
        DialogButtons {
            Button("Revoke access") {
                Task { if await session.perform("Access revoked", { try await session.tally.revoke(id) }) { navigator.dialog = nil } }
            }
            .buttonStyle(.tally(.destructive)).disabled(session.isLocked)
        }
    }
}

private struct DialogText: View {
    let title: String
    let text: String
    var body: some View {
        Text(title).face(Theme.heading).fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
        Note(text, face: Theme.body)
    }
}

/// Cancel, then what the dialog is for.
private struct DialogButtons<Action: View>: View {
    @Environment(Navigator.self) private var navigator
    var cancel = "Cancel"
    @ViewBuilder let action: Action
    var body: some View {
        HStack(spacing: 8) {
            Spacer(minLength: 0)
            Button(cancel) { navigator.dialog = nil }.buttonStyle(.tally).keyboardShortcut(.cancelAction)
            action
        }
        .padding(.top, 2)
    }
}

/// The name and icon a machine has in every client.
private struct ProfileForm: View {
    @Environment(Session.self) private var session
    @Environment(Navigator.self) private var navigator
    let machine: Machine
    @State private var name: String
    @State private var icon: MachineIcon

    init(_ machine: Machine) {
        self.machine = machine
        _name = State(initialValue: machine.name == machine.defaultName ? "" : machine.name)
        _icon = State(initialValue: machine.icon)
    }

    var body: some View {
        DialogText(title: "Name and icon", text: machine.name)
        VStack(alignment: .leading, spacing: 6) {
            Labeled("Name") { Entry("Name", prompt: machine.defaultName, text: $name) }
            Note("Leave it empty to use \(machine.defaultName).")
        }
        Labeled("Icon") {
            let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 3)
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(MachineIcon.choices, id: \.icon) { choice in
                    Button { icon = choice.icon } label: {
                        VStack(spacing: 6) {
                            Image(systemName: Theme.Symbol.machine(choice.icon)).font(.system(size: 20, weight: .medium)).frame(height: 24).accessibilityHidden(true)
                            Text(choice.name)
                        }
                    }
                    .buttonStyle(ChoiceStyle(isSelected: icon == choice.icon)).accessibilityAddTraits(icon == choice.icon ? .isSelected : [])
                }
            }
            .accessibilityElement(children: .contain).accessibilityLabel("Icon")
        }
        DialogButtons {
            Button("Save") {
                Task {
                    if await session.perform("Machine saved", { try await session.tally.setProfile(name: name, icon: icon, of: machine.id) }) { navigator.dialog = nil }
                }
            }
            .buttonStyle(.tally(.primary)).keyboardShortcut(.defaultAction).disabled(session.isLocked || machine.isOffline)
        }
    }
}

/// An address and a code from another server: to link it with this one, or to use it instead.
private struct LinkForm: View {
    enum Kind { case machine, server }

    @Environment(Session.self) private var session
    @Environment(Navigator.self) private var navigator
    let kind: Kind
    @State private var address = ""
    @State private var code = ""

    var body: some View {
        DialogText(title: kind == .machine ? "Link another machine" : "Use another server",
                   text: "Run “tally pair” on the other machine for a code. Use HTTPS outside a private network.")
        Labeled("Server address") { Entry("Server address", prompt: "https://devbox.example.com", text: $address) }
        Labeled("Pairing code") { Entry("Pairing code", prompt: "ABCD-2345", text: $code) }
        DialogButtons {
            Button(kind == .machine ? "Link machine" : "Connect") { Task { await submit() } }
                .buttonStyle(.tally(.primary)).keyboardShortcut(.defaultAction).disabled(address.isEmpty || code.isEmpty || session.isBusy || kind == .machine && session.isLocked)
        }
    }

    private func submit() async {
        let done = switch kind {
        case .machine:
            await session.perform("Machine linked") {
                try await session.tally.link(to: address.trimmingCharacters(in: .whitespaces), code: code.trimmingCharacters(in: .whitespaces))
            }
        case .server:
            await session.perform("Connected to \(address)", needsConnection: false) {
                try await session.tally.pair(with: .remote(address: address), code: code, name: "Tally on \(Host.current().localizedName ?? "a Mac")")
            }
        }
        if done { navigator.dialog = nil }
    }
}

/// Lets another device use the connected server.
struct PairForm: View {
    @Environment(Session.self) private var session
    @State private var access = Access.read
    @State var result: PairingCode?

    var body: some View {
        // The server's own address is no use to another device when only this Mac can open it.
        DialogText(title: "Pair a device", text: ["localhost", "127.0.0.1", "::1"].contains(address.host() ?? "")
            ? "On the other device, open this Mac’s tunnel or network address, then enter the code."
            : "On the other device, open \(address.absoluteString), then enter the code.")
        if let result, result.expiresAt > session.now {
            VStack(alignment: .leading, spacing: 6) {
                Text(access.name).face(Theme.strong)
                Text(result.code).face(Theme.code).textSelection(.enabled).fixedSize()
                    .accessibilityLabel("Pairing code").accessibilityValue(result.code.map(String.init).joined(separator: " "))
                Note("Use once before \(exact(result.expiresAt)).")
            }
            .padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
            DialogButtons(cancel: "Done") {
                Button("Copy code") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(result.code, forType: .string)
                }
                .buttonStyle(.tally(.primary))
            }
        } else {
            if result != nil { Note("Code expired") }
            SettingRow("Access", note: access == .full ? "Can switch accounts and change settings" : "Can see usage, but change nothing") {
                Select(label: "Access", options: [.init(value: .read, title: "Read-only"), .init(value: .full, title: "Full")], value: $access)
            }
            DialogButtons {
                Button("Create code") { Task { await session.perform { result = try await session.tally.pairingCode(access: access) } } }
                    .buttonStyle(.tally(.primary)).keyboardShortcut(.defaultAction).disabled(session.isLocked)
            }
        }
    }

    private var address: URL { session.tally.address }
}

/// The outcome of a command, above whatever window is open.
struct NoticeView: View {
    @Environment(Session.self) private var session
    let notice: Session.Notice
    var body: some View {
        let ink = notice.isError ? Theme.warning : Theme.sheet
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        HStack(spacing: 10) {
            Text(notice.message).face(Theme.body, ink).fixedSize(horizontal: false, vertical: true)
            if session.undoTarget != nil {
                Button("Undo") { Task { await session.undo() } }.buttonStyle(.tally).disabled(session.isLocked)
            }
            Button { session.notice = nil } label: {
                Image(systemName: Theme.Symbol.close).font(.system(size: 11, weight: .bold)).foregroundStyle(ink).frame(width: 24, height: 24).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help("Dismiss").accessibilityLabel("Dismiss")
        }
        .padding(.leading, 14).padding(.trailing, 8).padding(.vertical, 6).frame(minHeight: 40)
        .background { shape.fill(notice.isError ? Theme.sheet : Theme.ink).shadow(color: .black.opacity(0.2), radius: 12, y: 6) }
        .overlay(shape.strokeBorder(notice.isError ? Theme.edge : .clear)).padding(.horizontal, 12)
        .onHover { session.isNoticeHeld = $0 }.onDisappear { session.isNoticeHeld = false }
        .accessibilityElement(children: .contain)
    }
}

/// Puts notices, and in the popover also dialogs, on top of a window's content.
struct Overlays: ViewModifier {
    @Environment(Session.self) private var session
    @Environment(Navigator.self) private var navigator
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        @Bindable var navigator = navigator
        let inPlace = navigator.surface == .popover ? navigator.dialog : nil
        content
            .overlay(alignment: .bottom) {
                ZStack(alignment: .bottom) {
                    if let notice = session.notice, navigator.dialog == nil {
                        NoticeView(notice: notice).id(notice.id).padding(.bottom, 12).transition(entrance)
                    }
                }
                .animation(reduceMotion ? nil : Theme.appear, value: session.notice?.id)
            }
            .disabled(inPlace != nil).accessibilityHidden(inPlace != nil)
            .overlay {
                ZStack {
                    if let inPlace {
                        Theme.backdrop.onTapGesture { navigator.dialog = nil }.accessibilityHidden(true)
                        let shape = RoundedRectangle(cornerRadius: Theme.panelRadius, style: .continuous)
                        DialogView(dialog: inPlace).clipShape(shape)
                            .background { shape.fill(Theme.sheet).shadow(color: .black.opacity(0.3), radius: 24, y: 12) }
                            .overlay(shape.strokeBorder(Theme.dialogEdge)).padding(16).transition(entrance)
                    }
                }
                .animation(reduceMotion ? nil : Theme.appear, value: inPlace)
            }
            .sheet(item: Binding(get: { navigator.surface == .settings ? navigator.dialog : nil }, set: { navigator.dialog = $0 })) { dialog in
                DialogView(dialog: dialog).asSheet().environment(session).environment(navigator)
            }
    }

    private var entrance: AnyTransition { .asymmetric(insertion: .opacity.combined(with: .offset(y: 12)), removal: .identity) }
}

extension Tally {
    /// Where the connected server is.
    var address: URL {
        switch server {
        case .local: localAddress
        case .remote(let url): url
        }
    }
}
