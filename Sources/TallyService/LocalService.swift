import Foundation
import Observation
import ServiceManagement
import TallyClient

/// Keeps the server inside this app's bundle running in the background: from the first launch, after the app quits, after
/// a crash and from login on. launchd does the running; this registers the agent, replaces it after an app update and
/// says what is wrong.
@MainActor @Observable
public final class LocalService {
    public enum Status: Equatable, Sendable {
        case checking
        case starting
        case running
        /// `turnOff` was used.
        case off
        /// Tally is turned off under Login Items in System Settings, and only the user can turn it on again.
        case needsApproval
        /// Another program listens on the server's port. That can also be a Tally server that this app did not start,
        /// which the app can still use when it shares this server's state directory.
        case portTaken(by: String)
        /// The app has to be in a permanent folder, such as Applications, before it can install a service.
        case misplaced
        /// launchd keeps starting the server and it keeps stopping. The log says why.
        case failing(log: URL)
        /// macOS refused to change the service.
        case refused(String)
    }

    public internal(set) var status = Status.checking
    /// Whether the server should run in the background. On until `turnOff`.
    public internal(set) var isOn: Bool
    /// Where the bundled server listens and keeps its state.
    public let server: LocalServer

    @ObservationIgnored private let agent: LaunchAgent
    @ObservationIgnored private let current: ServicePlan.Build
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let system: any ServiceSystem
    @ObservationIgnored private let pause: Duration
    @ObservationIgnored private var work: Task<Void, Never>?

    private static let offKey = "serverTurnedOff"
    private static let registeredKey = "registeredServer"
    /// How often to look for the server before registering it once more, and again before giving up. A server needs less
    /// than a second to start, but launchd waits 10 before it restarts one that stopped soon after its start.
    private static let patience = 24

    /// - Returns: nil when the bundle has no server inside, such as a bare executable.
    public convenience init?(bundle: Bundle = .main, defaults: UserDefaults = .standard) {
        guard let agent = LaunchAgent(bundle: bundle.bundleURL) else { return nil }
        let version = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        self.init(agent: agent, current: .init(version: version, path: bundle.bundlePath), defaults: defaults,
                  system: Launchd(agent: agent, bundle: bundle.bundleURL), pause: .milliseconds(500))
    }

    init(agent: LaunchAgent, current: ServicePlan.Build, defaults: UserDefaults, system: any ServiceSystem, pause: Duration) {
        self.agent = agent
        self.current = current
        self.defaults = defaults
        self.system = system
        self.pause = pause
        server = agent.server
        isOn = !defaults.bool(forKey: Self.offKey)
    }

    /// Finds out how the server is doing and does what is needed to keep it running. Call it at launch and whenever the
    /// connection to the local server changes, which is also how a change in System Settings is noticed.
    public func check() async {
        let earlier = work
        let mine = Task {
            await earlier?.value
            await settle()
        }
        work = mine
        await mine.value
    }

    public func turnOn() async { await turn(on: true) }

    /// Stops the server and removes it from the login items. Its state directory stays, because the reset journal in it
    /// is what stops a repeated request from spending a second banked reset. Use it before deleting the app.
    public func turnOff() async { await turn(on: false) }

    public static func openLoginItemsSettings() { SMAppService.openSystemSettingsLoginItems() }

    private func turn(on: Bool) async {
        isOn = on
        defaults.set(!on, forKey: Self.offKey)
        await check()
    }

    private func settle() async {
        // Another copy of the app, such as `Tally --server off`, may have changed it.
        isOn = !defaults.bool(forKey: Self.offKey)
        do {
            if try await settled(after: Self.patience) { return }
            // macOS remembers the code signature it first registered. It looks at an ad-hoc signature, or one from another
            // team, again only when launchd retries a failed launch, so the first registration after that never starts.
            try await replace()
            if try await settled(after: Self.patience) { return }
            status = .failing(log: agent.log)
        } catch {
            // Registering fails when the user has turned Tally off, and then the registration says so.
            status = system.registration == .denied ? .needsApproval : .refused(error.localizedDescription)
        }
    }

    /// Carries out the plan until nothing is left to do. Returns false when that has not happened after so many looks.
    private func settled(after looks: Int) async throws -> Bool {
        for _ in 0..<looks {
            switch await plan().next {
            case .register:
                try register()
            case .replace:
                try await replace()
            case .unregister:
                try await system.unregister()
                registered = nil
            case .wait:
                status = .starting
                try? await Task.sleep(for: pause)
            case .rest(let result):
                status = result
                return true
            }
        }
        return false
    }

    private func register() throws {
        try system.register()
        registered = current
    }

    private func replace() async throws {
        status = .starting
        try await system.unregister()
        registered = nil
        try register()
    }

    private func plan() async -> ServicePlan {
        ServicePlan(wanted: isOn, registration: system.registration, registered: registered, current: current,
                    temporary: system.isTemporary, program: agent.program, owner: await system.portOwner())
    }

    private var registered: ServicePlan.Build? {
        get { defaults.data(forKey: Self.registeredKey).flatMap { try? JSONDecoder().decode(ServicePlan.Build.self, from: $0) } }
        set { defaults.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.registeredKey) }
    }
}

/// What macOS knows and can do about the agent.
@MainActor protocol ServiceSystem {
    var registration: ServicePlan.Registration { get }
    var isTemporary: Bool { get }
    func portOwner() async -> PortOwner?
    func register() throws
    /// Returns after the running server has stopped.
    func unregister() async throws
}

struct Launchd: ServiceSystem {
    let agent: LaunchAgent
    let bundle: URL

    private var service: SMAppService { .agent(plistName: agent.plistName) }

    var registration: ServicePlan.Registration {
        switch service.status {
        case .enabled: .enabled
        case .requiresApproval: .denied
        // macOS answers notFound for an agent that was never registered.
        case .notRegistered, .notFound: .none
        @unknown default: .none
        }
    }

    var isTemporary: Bool {
        let readOnly = try? bundle.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly
        return readOnly == true || bundle.path(percentEncoded: false).contains("/AppTranslocation/")
    }

    @concurrent func portOwner() async -> PortOwner? {
        agent.server.url.port.flatMap(UInt16.init(exactly:)).flatMap(PortOwner.of(port:))
    }

    func register() throws { try service.register() }
    func unregister() async throws { try await service.unregister() }
}
