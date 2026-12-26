import SwiftUI
import TallyClient
import TallyService

/// What opens below the menu bar.
struct PopoverView: View {
    @Environment(Session.self) private var session
    @Environment(Navigator.self) private var navigator
    @Binding var appearance: Appearance
    let service: LocalService
    /// A version that Sparkle found and the person has not looked at yet.
    var update: String?
    let actions: Actions

    struct Actions {
        var showSettings: (Navigator.Pane) -> Void = { _ in }
        var installUpdate = {}
        var quit = {}
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Hairline()
            Group {
                if let state = session.state {
                    Accounts(state: state)
                } else {
                    StartView(service: service, showSettings: { actions.showSettings(.general) })
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity).modifier(Overlays())
            Hairline()
            footer
        }
        .symbolRenderingMode(.monochrome).scrollIndicators(.never).background(Theme.page).background(Theme.sheet.ignoresSafeArea())
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            if let route = navigator.path.last, let state = session.state {
                IconButton(Theme.Symbol.back, "Back") { navigator.back() }.keyboardShortcut("[", modifiers: .command)
                RouteTitle(route: route, state: state)
            } else {
                TallyMark()
                Text("Tally").face(Theme.heading).accessibilityAddTraits(.isHeader)
            }
            Spacer(minLength: 4)
            if session.isReadOnly { Text("Read-only").face(Theme.small, Theme.secondary).fixedSize() }
            RefreshButton()
            IconButton(appearance.symbol, "Appearance: \(appearance.rawValue). Switch to \(appearance.next.rawValue)") { appearance = appearance.next }
        }
        .padding(.leading, navigator.path.isEmpty ? 14 : 8).padding(.trailing, 8).frame(height: Theme.toolbarHeight).background(Theme.sheet)
        .disabled(navigator.dialog != nil)
    }

    private var footer: some View {
        HStack(spacing: 0) {
            Group {
                Button("Activity") { actions.showSettings(.activity) }
                Button("Machines") { actions.showSettings(.machines) }
                Spacer(minLength: 0)
                if let update {
                    Button("Update to \(update)", action: actions.installUpdate)
                    Spacer(minLength: 0)
                }
                Button("Settings…") { actions.showSettings(.general) }
            }
            .disabled(navigator.dialog != nil)
            Button("Quit", action: actions.quit)
        }
        .buttonStyle(.tally(.quiet)).padding(.horizontal, 6).frame(height: Theme.footerHeight).background(Theme.sheet)
    }
}

struct RefreshButton: View {
    @Environment(Session.self) private var session
    var body: some View {
        IconButton(Theme.Symbol.refresh, "Refresh usage") { Task { await session.refresh() } }.disabled(session.isLocked).keyboardShortcut("r", modifiers: .command)
    }
}

/// The title of an open chooser or account.
struct RouteTitle: View {
    let route: Navigator.Route
    let state: TallyState
    var body: some View {
        switch route {
        case .chooser(let id):
            if let machine = state.machine(id.machine) {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Use another account").face(Theme.subheading).accessibilityAddTraits(.isHeader)
                    Name(Slot(machine, id.integration, in: state, now: state.generatedAt).title, Theme.small, Theme.secondary)
                }
            }
        case .account(let id):
            if let subscription = state.subscription(id) {
                Tile(subscription)
                VStack(alignment: .leading, spacing: 0) {
                    Name(subscription.name, Theme.subheading).textSelection(.enabled).accessibilityAddTraits(.isHeader)
                    Text(subscription.sourceAndPlan(subscription.source(state.logins(of: id).map(\.login)))).face(Theme.small, Theme.secondary).lineLimit(1)
                }
            }
        }
    }
}

/// What to show before there is any state.
struct StartView: View {
    @Environment(Session.self) private var session
    let service: LocalService
    let showSettings: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            switch session.tally.connection {
            case .connecting, .live:
                Text("Connecting…").face(Theme.body, Theme.secondary)
            case .signedOut:
                message("Signed out", "\(session.tally.address.absoluteString) no longer accepts this Mac.")
                Button("Open settings", action: showSettings).buttonStyle(.tally(.primary))
            case .lost(let error):
                if session.tally.server == .local {
                    let words = ServiceWords(service.status, isOn: service.isOn, address: session.tally.localAddress, isConnected: false)
                    if words.isProblem {
                        message(words.title, words.detail)
                        ServiceButton(action: words.action, service: service, kind: .primary)
                    } else {
                        Text("Starting Tally’s server…").face(Theme.body, Theme.secondary)
                    }
                } else {
                    message("Connection lost", "\(error.message) Tally keeps trying.")
                    Button("Open settings", action: showSettings).buttonStyle(.tally)
                }
            }
        }
        .multilineTextAlignment(.center).padding(32).frame(maxWidth: 380, maxHeight: .infinity)
    }

    @ViewBuilder private func message(_ title: String, _ text: String?) -> some View {
        Text(title).face(Theme.heading).accessibilityAddTraits(.isHeader)
        if let text { Note(text, face: Theme.body) }
    }
}

/// The one thing a person can do about the server on this Mac.
struct ServiceButton: View {
    let action: ServiceWords.Action?
    let service: LocalService
    var kind = TallyButtonStyle.Kind.plain
    var body: some View {
        switch action {
        case .turnOn: Button("Turn on") { Task { await service.turnOn() } }.buttonStyle(.tally(kind))
        case .openLoginItems: Button("Open Login Items") { LocalService.openLoginItemsSettings() }.buttonStyle(.tally(kind))
        case .tryAgain: Button("Try again") { Task { await service.check() } }.buttonStyle(.tally(kind))
        case .showLog(let log):
            HStack(spacing: 8) {
                Button("Show log") { NSWorkspace.shared.activateFileViewerSelecting([log]) }.buttonStyle(.tally)
                Button("Try again") { Task { await service.check() } }.buttonStyle(.tally(kind))
            }
        case nil: EmptyView()
        }
    }
}
