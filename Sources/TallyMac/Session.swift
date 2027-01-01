import Accessibility
import Foundation
import Observation
import TallyClient

/// What the popover and the settings window share: the clock, the one command in flight and its outcome.
@MainActor @Observable
final class Session {
    struct Notice: Equatable, Identifiable {
        /// The switch a notice can take back.
        struct Undo: Equatable {
            let machine: Machine.ID
            let previous: Login.ID
            let current: Login.ID
        }

        let id = UUID()
        let message: String
        var isError = false
        var undo: Undo?
    }

    let tally: Tally
    let notifications: AccountNotifications
    private(set) var now: Date
    private(set) var isBusy = false
    var notice: Notice?
    /// Counts refreshes a person asked for, so that views read what the state does not carry again.
    private(set) var refreshes = 0
    /// Login IDs are unique only within their machine.
    private var threadPins: [Machine.ID: [Login.ID: LoginPins]] = [:]
    /// The pointer is on the notice, so it stays.
    @ObservationIgnored var isNoticeHeld = false
    /// The windows that show notices now. Nobody can read one that is hidden, so its time stands still.
    @ObservationIgnored var visibleSurfaces: Set<Navigator.Surface> = []

    @ObservationIgnored private let clock: () -> Date

    init(tally: Tally, notifications: AccountNotifications = AccountNotifications(), clock: @escaping () -> Date = Date.init) {
        self.tally = tally
        self.notifications = notifications
        self.clock = clock
        now = clock()
    }

    /// What the server last said. Without a connection nothing in it counts as current.
    var state: TallyState? {
        if case .lost = tally.connection { tally.state?.stale } else { tally.state }
    }
    var isLost: Bool { tally.connection != .live }
    var isReadOnly: Bool { tally.access == .read }
    /// Whether commands must wait or are not allowed.
    var isLocked: Bool { !tally.canChange || isBusy }
    func canChangeFailover(on machine: Machine) -> Bool { !isLocked && !machine.isOffline && machine.openCode.error == nil }

    /// Moves the clock and counts down the notice. Never returns.
    func run() async {
        var untilTick = 15.0
        var shown: (id: UUID, left: Double)?
        while !Task.isCancelled {
            // Four looks a second are only worth it while a notice is up.
            let step = notice == nil ? 1.0 : 0.25
            try? await Task.sleep(for: .seconds(step))
            untilTick -= step
            if untilTick <= 0 { tick(); untilTick = 15 }
            guard let notice, !notice.isError else { shown = nil; continue }
            if shown?.id != notice.id { shown = (notice.id, notice.undo == nil ? 4 : 10) }
            if !isNoticeHeld, !visibleSurfaces.isEmpty { shown!.left -= step }
            if shown!.left <= 0 { self.notice = nil }
        }
    }

    func tick() { now = clock() }

    func pinnedThreads(to login: Login, on machine: Machine) -> LoginPins { threadPins[machine.id]?[login.id] ?? LoginPins() }

    /// Reads the pinned threads on these machines now and every minute until it is cancelled. A machine that does not
    /// answer counts as having none.
    func followThreadPins(on machines: [Machine.ID]) async {
        while !Task.isCancelled {
            for id in threadPins.keys where !machines.contains(id) { threadPins[id] = nil }
            await withTaskGroup(of: (Machine.ID, [Login.ID: LoginPins]).self) { [tally, now = clock()] group in
                for machine in machines {
                    group.addTask {
                        let pins = try? await tally.threadPins(on: machine)
                        return (machine, LoginPins.byLogin(pins ?? [], now: now))
                    }
                }
                for await (machine, pins) in group where !Task.isCancelled && threadPins[machine] != pins { threadPins[machine] = pins }
            }
            try? await Task.sleep(for: .seconds(60))
        }
    }

    /// Runs one command at a time and shows its outcome. A command for another server need not wait for this one.
    /// - Parameter success: What to say when it worked, read after the command has finished.
    @discardableResult
    func perform(_ success: @autoclosure () -> String? = nil, undo: Notice.Undo? = nil, needsConnection: Bool = true, _ command: () async throws -> Void) async -> Bool {
        guard !isBusy, !needsConnection || !isLost else { return false }
        isBusy = true
        notice = nil
        defer { isBusy = false; tick() }
        do {
            try await command()
            if let success = success() { show(Notice(message: success, undo: undo)) }
            return true
        } catch is CancellationError {
            return false
        } catch {
            show(Notice(message: error.localizedDescription, isError: true))
            return false
        }
    }

    private func show(_ notice: Notice) {
        self.notice = notice
        AccessibilityNotification.Announcement(notice.message).post()
    }

    // MARK: Commands with a rule of their own

    func refresh() async {
        await perform("Usage refreshed") {
            try await tally.refresh()
            refreshes += 1
        }
    }

    func use(_ login: Login, on machine: Machine) async -> Bool {
        let old = machine.logins.first { $0.active && $0.integration == login.integration }
        // Going back to an API key would start billing per token without asking.
        let undo = old.flatMap { old in
            state?.subscription(old.subscriptionId)?.kind == .subscription ? Notice.Undo(machine: machine.id, previous: old.id, current: login.id) : nil
        }
        return await perform("\(machine.name) switched to \(login.label)", undo: undo) { try await tally.activate(login.id, on: machine.id) }
    }

    /// The login an undo returns to, while that still makes sense.
    var undoTarget: (machine: Machine, login: Login)? {
        guard let undo = notice?.undo, let state, let machine = state.machine(undo.machine),
              let previous = machine.logins.first(where: { $0.id == undo.previous }), machine.canUse(previous),
              machine.logins.contains(where: { $0.id == undo.current && $0.active && $0.integration == previous.integration }),
              state.subscription(previous.subscriptionId)?.kind == .subscription else { return nil }
        return (machine, previous)
    }

    func undo() async {
        guard let (machine, login) = undoTarget else { return }
        await perform("\(login.label) restored on \(machine.name)") { try await tally.activate(login.id, on: machine.id) }
    }

    func togglePin(_ id: Subscription.ID) async {
        guard let pins = state?.pins else { return }
        let isPinned = pins.contains(id)
        await perform(isPinned ? "Pin removed" : "Pinned to menu bar") { try await tally.setPins(isPinned ? pins.filter { $0 != id } : pins + [id]) }
    }

    func movePin(_ id: Subscription.ID, by offset: Int) async {
        guard let pins = state?.pins, let index = pins.firstIndex(of: id), pins.indices.contains(index + offset) else { return }
        await perform { try await tally.setPins(pins.moving(index, to: index + offset)) }
    }
}

extension Array {
    /// The same elements with one taken out and put back at another position.
    func moving(_ source: Int, to destination: Int) -> Self {
        var result = self
        result.insert(result.remove(at: source), at: destination)
        return result
    }
}

/// Where one window is: its page, what is open on it and the question it asks.
@MainActor @Observable
final class Navigator {
    enum Surface { case popover, settings }

    enum Pane: String, CaseIterable, Identifiable {
        case general = "General", accounts = "Accounts", activity = "Activity", machines = "Machines"
        var id: Self { self }
        var symbol: String {
            switch self {
            case .general: Theme.Symbol.general
            case .accounts: Theme.Symbol.accounts
            case .activity: Theme.Symbol.activity
            case .machines: Theme.Symbol.machines
            }
        }
    }

    /// What is open on top of the account list.
    enum Route: Hashable {
        case chooser(Slot.ID)
        case account(Subscription.ID)
    }

    /// A row that keyboard focus can return to.
    enum Row: Hashable {
        case slot(Slot.ID)
        /// The slot's own button, which opens the chooser.
        case another(Slot.ID)
        case other(Subscription.ID)
    }

    enum Dialog: Hashable, Identifiable {
        case useKey(Machine.ID, Login.ID)
        /// `credit` is nil when an unanswered request is repeated.
        case spendReset(Subscription.ID, credit: ResetChoice?)
        case profile(Machine.ID)
        case unlink(Machine.ID)
        case revoke(Client.ID, name: String)
        case link, pair, connect
        var id: Self { self }
    }

    struct ResetChoice: Hashable {
        let id: ResetCredit.ID
        let machine: Machine.ID
        let title: String
        let expiry: String
    }

    let surface: Surface
    var pane = Pane.general { didSet { if pane != oldValue { path = [] } } }
    var path: [Route] = []
    var dialog: Dialog?
    /// The failover rules that are open.
    var openRules: Set<Slot.ID> = []
    /// The row that opened the current route.
    var origin: Row?

    init(_ surface: Surface) { self.surface = surface }

    func open(_ route: Route, from row: Row? = nil) {
        if let row { origin = row }
        path.append(route)
    }

    /// Closes the topmost thing. Returns false when there was none.
    @discardableResult
    func back() -> Bool {
        if dialog != nil {
            dialog = nil
        } else if !path.isEmpty {
            path.removeLast()
        } else {
            return false
        }
        return true
    }

    func home() {
        dialog = nil
        path = []
    }
}
