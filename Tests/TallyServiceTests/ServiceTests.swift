import Darwin
import Foundation
import Testing
import TallyClient
@testable import TallyService

private let program = URL(filePath: "/Applications/Tally.app/Contents/Helpers/tally")
private let ours = PortOwner(pid: 10, program: program)
private let stranger = PortOwner(pid: 20, program: URL(filePath: "/usr/local/bin/tally"))
private let v1 = ServicePlan.Build(version: "1", path: "/Applications/Tally.app")
private let v2 = ServicePlan.Build(version: "2", path: "/Applications/Tally.app")

struct ServicePlanTests {
    private func next(wanted: Bool = true, _ registration: ServicePlan.Registration, registered: ServicePlan.Build? = v1,
                      temporary: Bool = false, owner: PortOwner? = nil) -> ServicePlan.Step {
        ServicePlan(wanted: wanted, registration: registration, registered: registered, current: v1, temporary: temporary,
                    program: program, owner: owner).next
    }

    @Test func installsOnceAndThenWaitsForTheServer() {
        #expect(next(.none, registered: nil) == .register)
        #expect(next(.enabled) == .wait)
        #expect(next(.enabled, owner: ours) == .rest(.running))
    }

    @Test func replacesAnotherBuildEvenWhileItsServerRuns() {
        #expect(next(.enabled, registered: v2, owner: ours) == .replace)
        #expect(next(.enabled, registered: nil, owner: ours) == .replace)
        #expect(next(.enabled, registered: .init(version: "1", path: "/Users/max/Downloads/Tally.app")) == .replace)
    }

    @Test func leavesTheUsersChoiceInSystemSettingsAlone() {
        #expect(next(.denied) == .rest(.needsApproval))
        #expect(next(.denied, registered: v2) == .rest(.needsApproval))
    }

    @Test func doesNotInstallOverAnotherProgramOnThePort() {
        #expect(next(.none, registered: nil, owner: stranger) == .rest(.portTaken(by: "tally (process 20)")))
        #expect(next(.enabled, owner: stranger) == .rest(.portTaken(by: "tally (process 20)")))
        #expect(next(.none, registered: nil, owner: PortOwner()) == .rest(.portTaken(by: "another user's program")))
    }

    @Test func removesTheServiceWhenItIsNotWanted() {
        #expect(next(wanted: false, .enabled, owner: ours) == .unregister)
        #expect(next(wanted: false, .denied) == .unregister)
        #expect(next(wanted: false, .none, owner: stranger) == .rest(.off))
    }

    @Test func doesNotInstallFromADiskImage() {
        #expect(next(.none, registered: nil, temporary: true) == .rest(.misplaced))
        #expect(next(.enabled, registered: v2, temporary: true) == .rest(.misplaced))
        #expect(next(wanted: false, .enabled, temporary: true) == .unregister)
    }
}

/// launchd as these tests need it: a registered build runs unless `starts` is false.
@MainActor private final class FakeSystem: ServiceSystem {
    var registration = ServicePlan.Registration.none
    var isTemporary = false
    var starts = true
    /// macOS still expects the signature of the last registration, until a launch has failed.
    var remembersOldSignature = false
    var refusal: (any Error)?
    var owner: PortOwner?
    var log: [String] = []

    func portOwner() async -> PortOwner? { owner }

    func register() throws {
        log.append("register")
        if let refusal { throw refusal }
        registration = .enabled
        if starts, !remembersOldSignature { owner = ours }
        remembersOldSignature = false
    }

    func unregister() async throws {
        log.append("unregister")
        registration = .none
        if owner == ours { owner = nil }
    }
}

@MainActor
struct LocalServiceTests {
    private let system = FakeSystem()
    private let directory = URL.temporaryDirectory.appending(path: "tally-service-tests-\(UUID().uuidString)")

    private func service(_ build: ServicePlan.Build = v1) -> LocalService {
        let agent = LaunchAgent(plistName: "test.plist", program: program,
                                server: LocalServer(url: URL(string: "http://127.0.0.1:1")!, stateDirectory: URL(filePath: "/tmp/state")),
                                log: URL(filePath: "/tmp/state/server.log"))
        return LocalService(agent: agent, current: build, defaults: UserDefaults(suiteName: directory.appending(path: "defaults").path())!, system: system, pause: .zero)
    }

    private func cleanUp() { try? FileManager.default.removeItem(at: directory) }

    @Test func installsOnFirstLaunchAndNotAgain() async {
        defer { cleanUp() }
        await service().check()
        let relaunched = service()
        await relaunched.check()
        #expect(relaunched.status == .running)
        #expect(system.log == ["register"])
    }

    @Test func restartsTheServerOnceAfterAnUpdate() async {
        defer { cleanUp() }
        await service(v1).check()
        let updated = service(v2)
        await updated.check()
        await updated.check()
        #expect(updated.status == .running)
        #expect(system.log == ["register", "unregister", "register"])
    }

    @Test func finishesAnUpdateThatWasInterrupted() async {
        defer { cleanUp() }
        await service(v1).check()
        system.refusal = CocoaError(.featureUnsupported)
        let interrupted = service(v2)
        await interrupted.check()
        guard case .refused = interrupted.status else { Issue.record("\(interrupted.status)"); return }
        system.refusal = nil
        let next = service(v2)
        await next.check()
        #expect(next.status == .running)
    }

    @Test func followsSystemSettings() async {
        defer { cleanUp() }
        let service = service()
        await service.check()
        system.registration = .denied
        system.owner = nil
        await service.check()
        #expect(service.status == .needsApproval)
        system.registration = .enabled
        system.owner = ours
        await service.check()
        #expect(service.status == .running)
        #expect(system.log == ["register"])
    }

    @Test func reportsADeniedInstallAsAChoiceNotAnError() async {
        defer { cleanUp() }
        system.refusal = CocoaError(.userCancelled)
        let service = service()
        system.registration = .denied
        await service.check()
        #expect(service.status == .needsApproval)
        #expect(system.log.isEmpty)
    }

    @Test func installsWhenThePortIsFreeAgain() async {
        defer { cleanUp() }
        system.owner = stranger
        let service = service()
        await service.check()
        #expect(service.status == .portTaken(by: "tally (process 20)"))
        #expect(system.log.isEmpty)
        system.owner = nil
        await service.check()
        #expect(service.status == .running)
    }

    @Test func givesUpWaitingForAServerThatKeepsStopping() async {
        defer { cleanUp() }
        system.starts = false
        let service = service()
        await service.check()
        #expect(service.status == .failing(log: URL(filePath: "/tmp/state/server.log")))
        #expect(system.log == ["register", "unregister", "register"])
    }

    @Test func registersTwiceWhenTheSignatureChanged() async {
        defer { cleanUp() }
        await service(v1).check()
        system.remembersOldSignature = true
        let updated = service(v2)
        await updated.check()
        #expect(updated.status == .running)
        #expect(system.log == ["register", "unregister", "register", "unregister", "register"])
    }

    @Test func staysOffUntilItIsTurnedOnAgain() async {
        defer { cleanUp() }
        let first = service()
        await first.check()
        await first.turnOff()
        #expect(first.status == .off)
        let relaunched = service()
        #expect(!relaunched.isOn)
        await relaunched.check()
        #expect(relaunched.status == .off)
        // The first copy still runs and notices the change.
        await relaunched.turnOn()
        await first.check()
        #expect(first.isOn)
        #expect(system.log == ["register", "unregister", "register"])
    }
}

@Test func readsTheAgentInsideTheBundle() throws {
    let bundle = URL.temporaryDirectory.appending(path: "tally-agent-\(UUID().uuidString).app")
    defer { try? FileManager.default.removeItem(at: bundle) }
    #expect(LaunchAgent(bundle: bundle) == nil)
    let folder = bundle.appending(path: "Contents/Library/LaunchAgents")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    func write(_ environment: [String: String]) throws {
        let plist: [String: Any] = ["Label": "x", "BundleProgram": "Contents/Helpers/tally", "EnvironmentVariables": environment]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: folder.appending(path: "x.server.plist"))
    }

    try write(["TALLY_LOG_FILE": "server.log"])
    let released = try #require(LaunchAgent(bundle: bundle))
    let state = URL.homeDirectory.appending(path: ".local/state/tally")
    #expect(released.plistName == "x.server.plist")
    #expect(released.program.path().hasSuffix(".app/Contents/Helpers/tally"))
    #expect(released.server.url.absoluteString == "http://127.0.0.1:7484")
    #expect(released.server.stateDirectory.path() == state.path())
    #expect(released.log.path() == state.appending(path: "server.log").path())

    try write(["TALLY_LISTEN": "127.0.0.1:7486", "TALLY_STATE_DIR": "/tmp/dev"])
    let development = try #require(LaunchAgent(bundle: bundle))
    #expect(development.server == LocalServer(url: URL(string: "http://127.0.0.1:7486")!, stateDirectory: URL(filePath: "/tmp/dev")))
}

@Test func findsTheProgramOnAPort() throws {
    let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    withUnsafeMutablePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            _ = bind(socket, $0, length)
            _ = getsockname(socket, $0, &length)
        }
    }
    let port = UInt16(bigEndian: address.sin_port)
    #expect(PortOwner.of(port: port) == nil)
    listen(socket, 1)
    #expect(PortOwner.of(port: port)?.pid == getpid())
    #expect(PortOwner.of(port: port)?.program?.lastPathComponent == ProcessInfo.processInfo.arguments[0].split(separator: "/").last.map(String.init))
    close(socket)
    #expect(PortOwner.of(port: port) == nil)
}
