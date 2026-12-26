import Foundation
import Observation
import ServiceManagement

/// Whether macOS opens the app at login. The server has its own launchd agent and does not depend on this.
@MainActor @Observable
final class LoginItem {
    struct System {
        var status: () -> SMAppService.Status = { SMAppService.mainApp.status }
        var register: () throws -> Void = { try SMAppService.mainApp.register() }
        var unregister: () throws -> Void = { try SMAppService.mainApp.unregister() }
    }

    private(set) var isOn = false
    private(set) var needsApproval = false
    private(set) var problem: String?

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let system: System
    // Tally 0.9 used this key too, so an update does not turn the login item on again.
    private static let setUpKey = "loginSetupCompleted"

    init(defaults: UserDefaults = .standard, system: System = System()) {
        self.defaults = defaults
        self.system = system
        read()
    }

    /// Turns it on the first time the app ever runs.
    func setUp() {
        if !defaults.bool(forKey: Self.setUpKey) { set(true) }
    }

    /// Reads what System Settings says now.
    func read() {
        let status = system.status()
        isOn = [.enabled, .requiresApproval].contains(status)
        needsApproval = status == .requiresApproval
    }

    func set(_ isOn: Bool) {
        do {
            if isOn != self.isOn { try isOn ? system.register() : system.unregister() }
            defaults.set(true, forKey: Self.setUpKey)
            problem = nil
        } catch {
            problem = "macOS did not change this: \(error.localizedDescription)"
        }
        read()
    }
}
