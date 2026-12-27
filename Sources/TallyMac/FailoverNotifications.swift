import Foundation
import Observation
import TallyClient
import UserNotifications

@MainActor @Observable
final class FailoverNotifications {
    struct System {
        var request: @MainActor () async throws -> Bool = {
            try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])
        }
        var denied: @MainActor () async -> Bool = {
            await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .denied
        }
        var post: @MainActor (String, String) async throws -> Void = { title, body in
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            try await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }

    private static let key = "failoverNotifications"
    private let defaults: UserDefaults
    private let system: System
    private(set) var isOn: Bool
    private(set) var isRequesting = false
    private(set) var isBlocked = false
    private(set) var problem: String?
    @ObservationIgnored private var server: Machine.ID?
    @ObservationIgnored private var seen: [Slot.ID: Date] = [:]

    init(defaults: UserDefaults = .standard, system: System = System()) {
        self.defaults = defaults
        self.system = system
        isOn = defaults.bool(forKey: Self.key)
    }

    func set(_ enabled: Bool) async {
        guard !isRequesting else { return }
        problem = nil
        if enabled {
            isRequesting = true
            defer { isRequesting = false }
            do {
                isBlocked = try await !system.request()
            } catch {
                problem = "Couldn’t request notifications. \(error.localizedDescription)"
                return
            }
        }
        isOn = enabled
        defaults.set(enabled, forKey: Self.key)
    }

    func readPermission() async {
        guard isOn, !isRequesting else { return }
        isBlocked = await system.denied()
    }

    func receive(_ state: TallyState) async {
        if server != state.machineId {
            seen.removeAll()
            server = state.machineId
        }
        for machine in state.machines {
            for rule in machine.failover {
                let slot = Slot.ID(machine: machine.id, integration: rule.integration)
                // A first snapshot includes history. Keep advancing even while alerts are off.
                let previous = seen[slot]
                let date = rule.last?.at ?? .distantPast
                if let previous, date <= previous { continue }
                seen[slot] = date
                guard previous != nil, isOn, let last = rule.last else { continue }
                let from = machine.logins.first { $0.id == last.fromLoginId }?.label ?? "another account"
                let to = machine.logins.first { $0.id == last.toLoginId }?.label ?? "a different account"
                do {
                    try await system.post("\(rule.integration.name) failover on \(machine.name)", "Switched from \(from) to \(to). \(last.reason)")
                    problem = nil
                } catch {
                    problem = "Couldn’t send a notification. \(error.localizedDescription)"
                }
            }
        }
    }
}
