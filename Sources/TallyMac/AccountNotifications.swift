import Foundation
import Observation
import TallyClient
import UserNotifications

/// Tells the person about automatic switches and about sign-ins that have ended or soon will.
@MainActor @Observable
final class AccountNotifications {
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
    private static let signInsKey = "signInNotifications"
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
                await post("\(rule.integration.name) failover on \(machine.name)", "Switched from \(from) to \(to). \(last.reason)")
            }
        }
        await receiveSignIns(state)
    }

    /// Notifies once when a login's sign-in is about to end and once when it has, also across restarts.
    private func receiveSignIns(_ state: TallyState) async {
        let told = Set(defaults.stringArray(forKey: Self.signInsKey) ?? [])
        var current: [String: (title: String, body: String)] = [:]
        for machine in state.machines {
            for login in machine.logins {
                guard let notice = login.notice else { continue }
                current["\(machine.id)/\(login.id)/\(login.needsSignIn ? "ended" : "ending")"] = ("\(login.integration.name) sign-in on \(machine.name)", notice)
            }
        }
        guard told != Set(current.keys) else { return }
        // Saved first, because another state can arrive while a notification is on its way.
        defaults.set(current.keys.sorted(), forKey: Self.signInsKey)
        guard isOn else { return }
        for key in current.keys.sorted() where !told.contains(key) {
            if let text = current[key] { await post(text.title, text.body) }
        }
    }

    private func post(_ title: String, _ body: String) async {
        do {
            try await system.post(title, body)
            problem = nil
        } catch {
            problem = "Couldn’t send a notification. \(error.localizedDescription)"
        }
    }
}
