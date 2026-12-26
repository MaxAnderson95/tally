import Foundation
import Testing
@testable import TallyClient
@testable import TallyMac

@MainActor @Suite(.serialized)
struct SessionTests {
    private let laptop = "machine_laptop"

    private func on(_ demo: Demo, _ test: (Stage) async throws -> Void) async throws {
        let stage = try Stage(demo)
        defer { stage.cleanUp() }
        try await test(stage)
    }

    private func use(_ name: String, on stage: Stage) async throws {
        let machine = try #require(stage.session.state?.machine(laptop))
        let login = try #require(machine.logins.first { $0.label == name && $0.integration == .anthropic })
        #expect(await stage.session.use(login, on: machine))
    }

    @Test func anAPIKeyIsOnlyUsedAfterAsking() async throws {
        try await on(Demo()) { stage in
            stage.popover.open(.chooser(.init(machine: laptop, integration: .anthropic)))
            await stage.showPopover()
            await stage.press("Use Company API on Laptop")
            guard case .useKey(laptop, _) = stage.popover.dialog else { Issue.record("Nothing asked"); return }
            #expect(stage.session.notice == nil)
            stage.popover.back()
            #expect(stage.popover.dialog == nil && stage.popover.path.count == 1)
        }
    }

    @Test func undoNeverLeadsBackToAnAPIKey() async throws {
        try await on(Demo()) { stage in
            try await use("Work", on: stage)
            #expect(stage.session.notice?.undo != nil)
        }
        var demo = try Demo()
        demo.edit("machines", where: { $0["id"] as? String == laptop }) { machine in
            machine["logins"] = (machine["logins"] as! [Demo.Object]).map { login in
                var login = login
                if login["integration"] as? String == "anthropic" { login["active"] = login["label"] as? String == "Company API" }
                return login
            }
        }
        try await on(demo) { stage in
            try await use("Work", on: stage)
            #expect(stage.session.notice != nil)
            #expect(stage.session.notice?.undo == nil)
        }
    }

    @Test func oneCommandRunsAtATime() async throws {
        try await on(Demo()) { stage in
            var second: Bool?
            let first = await stage.session.perform("Done") { second = await stage.session.perform("Too early") {} }
            #expect(first)
            #expect(second == false)
            #expect(stage.session.notice?.message == "Done")
        }
    }

    @Test func aReadOnlyClientIsOfferedNoChanges() async throws {
        try await on(Demo()) { stage in
            stage.tally.client = Client(id: "guest", name: "Guest", access: .read, createdAt: nil, machineId: nil)
            await stage.showPopover()
            #expect(stage.spoken.contains("Read-only"))
            #expect(!stage.spoken.contains { $0.hasPrefix("Use ") })
        }
    }

    @Test func aNoticeWaitsUntilSomeoneCanReadIt() async throws {
        try await on(Demo()) { seen in
            try await on(Demo()) { hidden in
                seen.session.visibleSurfaces = [.popover]
                let clocks = [seen, hidden].map { stage in Task { await stage.session.run() } }
                defer { clocks.forEach { $0.cancel() } }
                for stage in [seen, hidden] { stage.session.notice = .init(message: "Saved") }
                try await Task.sleep(for: .seconds(6))
                #expect(seen.session.notice == nil)
                #expect(hidden.session.notice != nil)
            }
        }
    }

    @Test func theLoginItemIsTurnedOnOnlyOnce() {
        let suite = "tally-mac-tests-\(UUID().uuidString)", defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var isEnabled = false
        let system = LoginItem.System(status: { isEnabled ? .enabled : .notRegistered }, register: { isEnabled = true }, unregister: { isEnabled = false })
        let item = LoginItem(defaults: defaults, system: system)
        item.setUp()
        #expect(item.isOn)
        item.set(false)
        LoginItem(defaults: defaults, system: system).setUp()
        #expect(!isEnabled)
    }
}
