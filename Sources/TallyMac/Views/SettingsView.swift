import SwiftUI
import TallyClient
import TallyService

/// The settings window: a list of pages and the chosen one.
struct SettingsView: View {
    @Environment(Session.self) private var session
    @Environment(Navigator.self) private var navigator
    @Binding var appearance: Appearance
    let service: LocalService
    let updater: Updater
    let loginItem: LoginItem
    var version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Hairline(vertical: true).ignoresSafeArea()
            GeometryReader { space in
                VStack(alignment: .leading, spacing: 0) { pane }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .environment(\.contentWidth, space.size.width - 2 * Theme.settingsMargin)
                .modifier(Overlays())
            }
        }
        .ignoresSafeArea().background(Theme.page.ignoresSafeArea())
        .symbolRenderingMode(.monochrome)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(Navigator.Pane.allCases.enumerated()), id: \.element) { index, pane in
                Button { navigator.pane = pane } label: {
                    HStack(spacing: 8) {
                        Image(systemName: pane.symbol).font(.system(size: 14, weight: .medium)).frame(width: 20)
                        Text(pane.rawValue)
                        Spacer(minLength: 0)
                    }
                }
                .buttonStyle(SidebarStyle(isSelected: navigator.pane == pane)).keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command)
                .accessibilityAddTraits(navigator.pane == pane ? .isSelected : [])
            }
            Spacer(minLength: 0)
        }
        // The window's own buttons sit above the first page.
        .padding(12).padding(.top, 36).frame(width: Theme.sidebarWidth).background(Theme.sheet)
    }

    @ViewBuilder private var pane: some View {
        switch navigator.pane {
        case .general:
            PaneTitle("General")
            Page { GeneralPane(appearance: $appearance, service: service, updater: updater, loginItem: loginItem, version: version) }
        case .accounts:
            if let state = session.state {
                if let route = navigator.path.last {
                    HStack(spacing: 8) {
                        IconButton(Theme.Symbol.back, "Back to accounts") { navigator.back() }.keyboardShortcut("[", modifiers: .command)
                        RouteTitle(route: route, state: state)
                        Spacer(minLength: 0)
                        RefreshButton()
                    }
                    .modifier(PaneHeader(leading: 16))
                } else {
                    PaneTitle("Accounts") { RefreshButton() }
                }
                Accounts(state: state)
            } else { start("Accounts") }
        case .activity:
            if let state = session.state { ActivityPane(state: state) } else { start("Activity") }
        case .machines:
            if let state = session.state { MachinesPane(state: state) } else { start("Machines") }
        }
    }

    @ViewBuilder private func start(_ title: String) -> some View {
        PaneTitle(title)
        StartView(service: service, showSettings: { navigator.pane = .general }).frame(maxWidth: .infinity)
    }
}

private struct SidebarStyle: ButtonStyle {
    let isSelected: Bool
    func makeBody(configuration: Configuration) -> some View { Look(isSelected: isSelected, configuration: configuration) }
    private struct Look: View {
        let isSelected: Bool
        let configuration: ButtonStyleConfiguration
        @Environment(\.isFocused) private var isFocused
        @State private var hovers = false
        var body: some View {
            let shape = RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
            configuration.label.face(isSelected ? Theme.strong : Theme.body, isSelected ? Theme.accent : Theme.secondary)
                .padding(.horizontal, 8).frame(height: 32)
                .background(isSelected ? Theme.wash : hovers ? Theme.raised : .clear, in: shape).contentShape(shape)
                .overlay { if isFocused { shape.strokeBorder(Theme.focus, lineWidth: 2) } }.focusEffectDisabled().onHover { hovers = $0 }
        }
    }
}

private struct PaneHeader: ViewModifier {
    var leading = Theme.settingsMargin
    func body(content: Content) -> some View {
        content.frame(minHeight: 34).padding(.leading, leading).padding(.trailing, Theme.settingsMargin).padding(.top, 22).padding(.bottom, 10)
    }
}

/// A page's title with its actions on the same line.
struct PaneTitle<Actions: View>: View {
    let title: String
    @ViewBuilder let actions: Actions
    init(_ title: String, @ViewBuilder actions: () -> Actions) { (self.title, self.actions) = (title, actions()) }
    var body: some View {
        HStack(spacing: 8) {
            Text(title).face(Theme.pageTitle).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            actions
        }
        .modifier(PaneHeader())
    }
}

extension PaneTitle where Actions == EmptyView {
    init(_ title: String) { self.init(title) { EmptyView() } }
}

// MARK: General

private struct GeneralPane: View {
    @Environment(Session.self) private var session
    @Environment(Navigator.self) private var navigator
    @Binding var appearance: Appearance
    let service: LocalService
    @Bindable var updater: Updater
    let loginItem: LoginItem
    let version: String

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Panel {
                row { SettingRow("Appearance") { Segments(label: "Appearance", options: Appearance.allCases, title: \.rawValue, value: $appearance) } }
                Hairline()
                row {
                    SettingRow("Open Tally at login", note: loginItem.problem ?? (loginItem.needsApproval ? "Turn on Tally under Login Items to allow it." : nil)) {
                        HStack(spacing: 10) {
                            if loginItem.needsApproval { Button("Open Login Items") { LocalService.openLoginItemsSettings() }.buttonStyle(.tally) }
                            Switch("Open Tally at login", isOn: .command(loginItem.isOn) { loginItem.set($0) })
                        }
                    }
                }
                Hairline()
                row {
                    let alerts = session.notifications
                    let blocked = alerts.isOn && alerts.isBlocked
                    SettingRow("Notifications", note: blocked
                        ? "Allow notifications for Tally in System Settings."
                        : alerts.problem ?? "Notify me when Tally switches accounts automatically, and when an account needs a new sign-in, on any machine.") {
                        HStack(spacing: 10) {
                            if blocked {
                                Button("Open System Settings") {
                                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!)
                                }.buttonStyle(.tally)
                            }
                            Switch("Notifications", isOn: .command(alerts.isOn) { enabled in Task { await alerts.set(enabled) } })
                                .disabled(alerts.isRequesting)
                        }
                    }
                }
            }
            Titled("Server") { Panel { server } }
            Titled("Updates") { Panel { updates } }
        }
        .onAppear { loginItem.read() }
        .task { await session.notifications.readPermission() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            // The person may come back from System Settings.
            loginItem.read()
            Task { await session.notifications.readPermission() }
            Task { await service.check() }
        }
    }

    private func row(@ViewBuilder _ content: () -> some View) -> some View { content().padding(.horizontal, 14).padding(.vertical, 10) }

    @ViewBuilder private var server: some View {
        let isLocal = session.tally.server == .local
        // A server that is off or starting is no reason for a warning.
        let words = ServiceWords(service.status, isOn: service.isOn, address: session.tally.localAddress, isConnected: isLocal && !session.isLost)
        let text = [words.title, words.detail].compactMap(\.self).joined(separator: ". ")
        let isBroken = words.isProblem && service.status != .off
        row {
            VStack(alignment: .leading, spacing: 10) {
                SettingRow("Server on this Mac", note: !isBroken ? text : service.isOn ? "Not running." : nil) {
                    Switch("Server on this Mac", isOn: .command(service.isOn) { isOn in Task { await isOn ? service.turnOn() : service.turnOff() } })
                }
                if isBroken {
                    Advice(text)
                    ServiceButton(action: words.action, service: service)
                }
            }
        }
        Hairline()
        row {
            VStack(alignment: .leading, spacing: 10) {
                SettingRow(isLocal ? "Showing this Mac’s server" : "Showing another server", note: connection) {
                    if isLocal {
                        Button("Use another server…") { navigator.dialog = .connect }.buttonStyle(.tally).disabled(session.isBusy)
                    } else {
                        HStack(spacing: 8) {
                            if session.tally.connection == .signedOut { Button("Pair again…") { navigator.dialog = .connect }.buttonStyle(.tally(.primary)) }
                            SignOutButton(title: session.tally.connection == .signedOut ? "Use this Mac" : "Sign out")
                        }
                    }
                }
                if case .lost(let error) = session.tally.connection, !isLocal || service.status == .running { Advice(error.message) }
                if session.tally.connection == .signedOut { Advice("This server no longer accepts this Mac.") }
            }
        }
    }

    private var connection: String {
        ([session.tally.address.absoluteString] + (session.isLost ? [] : [session.tally.access?.name ?? ""])).filter { !$0.isEmpty }.joined(separator: ", ")
    }

    @ViewBuilder private var updates: some View {
        row {
            SettingRow("Version \(version)", note: updater.pendingVersion.map { "Version \($0) is available." }) {
                Button("Check now") { updater.checkForUpdates() }.buttonStyle(.tally).disabled(!updater.canCheckForUpdates)
            }
        }
        Hairline()
        row { SettingRow("Check for updates automatically") { Switch("Check for updates automatically", isOn: $updater.checksAutomatically) } }
        Hairline()
        row {
            SettingRow("Install updates automatically", note: "Downloads updates in the background and installs them when Tally quits.") {
                Switch("Install updates automatically", isOn: $updater.installsAutomatically).disabled(!updater.checksAutomatically)
            }
        }
    }
}

/// Ends this app's access to another server and goes back to this Mac's own.
struct SignOutButton: View {
    @Environment(Session.self) private var session
    var title = "Sign out"
    var body: some View {
        Button(title) { Task { await session.perform("Using this Mac’s server", needsConnection: false) { try await session.tally.signOut() } } }
            .buttonStyle(.tally).disabled(session.isBusy)
    }
}
