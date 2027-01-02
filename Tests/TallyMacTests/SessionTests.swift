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
            await stage.press("Use another account for Claude on Laptop")
            #expect(stage.spoken.contains("Read-only access"))
            #expect(stage.spoken.contains("Use Work on Laptop") && !stage.canPress("Use Work on Laptop"))
        }
    }

    @Test func sleepingFailoverOnlyWakesOnAWritableMachine() async throws {
        var demo = try Demo()
        demo.sleepFailover()
        let wake = "Wake now for Claude failover on Laptop"
        try await on(demo) { stage in
            await stage.showPopover()
            #expect(stage.spoken.filter { $0.hasPrefix("Failover sleeping until ") }.count == 1)
            #expect(stage.canPress(wake))
            stage.tally.client = Client(id: "guest", name: "Guest", access: .read, createdAt: nil, machineId: nil)
            await stage.settle()
            #expect(!stage.canPress(wake))
        }
        demo.edit("machines", where: { $0["id"] as? String == laptop }) { $0["connection"] = "offline" }
        try await on(demo) { stage in
            await stage.showPopover()
            #expect(stage.spoken.contains(wake) && !stage.canPress(wake))
        }
    }

    @Test func aRowOpensItsAccountAndItsButtonTheOthers() async throws {
        for surface in [Navigator.Surface.popover, .settings] {
            try await on(Demo()) { stage in
                let navigator = surface == .popover ? stage.popover : stage.settings
                stage.settings.pane = .accounts
                if surface == .popover { await stage.showPopover() } else { await stage.showSettings() }
                let row = try #require(stage.spoken.first { $0.hasPrefix("Personal, In use, Claude") })
                await stage.press(row)
                let personal = stage.session.state?.machine(laptop)?.logins.first { $0.id == "cred_personal_laptop" }
                #expect(navigator.path == [.account(try #require(personal).subscriptionId)])
                #expect(!stage.spoken.contains("Pinned threads"))
                navigator.back()
                await stage.settle()
                await stage.press("Use another account for Claude on Laptop")
                #expect(navigator.path == [.chooser(.init(machine: laptop, integration: .anthropic))])
                navigator.back()
                await stage.settle()
                // Go is the only OpenCode Go login on Laptop.
                #expect(!stage.spoken.contains("Use another account for OpenCode Go on Laptop"))
            }
        }
    }

    @Test func antigravityShowsCachedQuotasWithoutLoginActions() async throws {
        var demo = try Demo()
        demo.antigravityAccounts()
        try await on(demo) { stage in
            let state = try #require(stage.session.state)
            #expect(state.others.map(\.name) == ["Research", "Studio"])
            #expect(state.menuBarPins == state.others)
            let research = try #require(state.subscription("research"))
            #expect(!Integration.ordered.contains(research.provider))
            #expect(PinFigures(research, now: state.generatedAt).lines.map(\.text) == ["72%", "8%"])
            let old = try #require(state.subscription("studio"))
            #expect(PinFigures(old, now: state.generatedAt).lines == [.init(text: "33%", level: .old, warns: false)])
            let description = state.menuBarDescription(now: state.generatedAt)
            #expect(description.contains("Research, Antigravity"))
            #expect(description.contains("Claude/GPT weekly: 8% left"))
            #expect(!description.contains("Not active"))

            await stage.showPopover()
            let rows = stage.spoken
            #expect(!rows.contains { $0.contains("Not in use") || $0.contains("Sign in to a provider") })
            let row = try #require(rows.first { $0.hasPrefix("Research, Antigravity / Google AI Pro") })
            await stage.press(row)
            let details = stage.spoken
            for limit in ["Gemini 5-hour 72%", "Gemini weekly 85%", "Claude/GPT 5-hour 51%", "Claude/GPT weekly 8%"] {
                #expect(details.contains { $0.hasPrefix(limit) })
            }
            #expect(stage.canPress("Pin to menu bar"))
            for action in ["Warm-ups", "Use ", "Same account", "Pinned threads", "Banked resets"] {
                #expect(!details.contains { $0.hasPrefix(action) })
            }

            stage.popover.back()
            await stage.settle()
            let studio = try #require(rows.first { $0.hasPrefix("Studio, Antigravity") })
            #expect(studio.contains("Reading failed"))
            await stage.press(studio)
            #expect(stage.spoken.contains("Could not read cached limits from T3 Code."))
            #expect(stage.spoken.contains { $0.hasPrefix("Stale. Updated") })
        }
    }

    @Test func idleAccountsCountOnlyActivePins() async throws {
        var demo = try Demo()
        demo.threadPins[laptop]?.append(Demo.pin("ses_work", "Build", "cred_work_laptop", "2026-12-25T23:00:00Z"))
        demo.threadPins[laptop]?.append(Demo.pin("ses_old_work", "Research", "cred_work_laptop", "2026-12-24T23:00:00Z"))
        demo.threadPins["machine_devbox"] = [Demo.pin("ses_work", "Deploy", "cred_work_devbox", "2026-12-25T23:25:00Z")]
        try await on(demo) { stage in
            await stage.showPopover()
            await stage.wait("the pins") { stage.spoken.contains { $0.hasPrefix("Side project, 2 active pins, Claude") } }
            // Work is active on Devbox, so only Laptop's list mentions the thread there.
            #expect(stage.spoken.contains { $0.hasPrefix("Work, In use, Claude") })
            stage.popover.open(.chooser(.init(machine: laptop, integration: .anthropic)))
            await stage.settle()
            #expect(stage.spoken.contains { $0.hasPrefix("Work, 1 active pin") })
            let work = try #require(stage.session.state?.machine(laptop)?.logins.first { $0.id == "cred_work_laptop" })
            stage.popover.open(.account(work.subscriptionId))
            await stage.settle()
            let rows = stage.spoken
            #expect(rows.contains("Pinned threads"))
            #expect(rows.contains("Active in the last 5 hours"))
            let deploy = try #require(rows.firstIndex(of: "Deploy, Devbox, 5m ago"))
            let build = try #require(rows.firstIndex(of: "Build, Laptop, 30m ago"))
            #expect(deploy < build)
            #expect(!rows.contains { $0.contains("Research") })
            await stage.press("Inactive (1)")
            #expect(stage.spoken.contains { $0.hasPrefix("Research, Laptop") })
        }
        demo.threadPins[laptop] = demo.threadPins[laptop]?.filter { $0["sessionId"] as? String == "ses_old" }
        try await on(demo) { stage in
            await stage.showPopover()
            let row = try #require(stage.spoken.first { $0.hasPrefix("Side project, Not in use, Claude") })
            await stage.press(row)
            #expect(stage.spoken.contains("No activity in the last 5 hours"))
            #expect(!stage.spoken.contains { $0.contains("ses_old") })
            await stage.press("Inactive (1)")
            #expect(stage.spoken.contains { $0.contains("ses_old") })
        }
        demo.threadPins = [:]
        try await on(demo) { stage in
            await stage.showPopover()
            #expect(stage.spoken.contains { $0.hasPrefix("Side project, Not in use, Claude") })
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

    @Test func failoverAlertsFollowNewSwitchesOnly() async throws {
        let suite = "tally-mac-tests-\(UUID().uuidString)", defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var sent: [String] = []
        let system = AccountNotifications.System(request: { true }, denied: { false }, post: { sent.append("\($0): \($1)") })
        let alerts = AccountNotifications(defaults: defaults, system: system)
        #expect(!alerts.isOn)
        await alerts.set(true)
        #expect(AccountNotifications(defaults: defaults, system: system).isOn)

        var demo = try Demo()
        // Sign-ins alert too, and have their own test.
        demo.edit("machines") { machine in
            machine["logins"] = (machine["logins"] as! [Demo.Object]).map { $0.merging(["notice": NSNull()]) { $1 } }
        }
        func switched(_ minute: Int, returning: Bool = false) throws -> TallyState {
            demo.editRule("anthropic", on: laptop) { rule in
                rule["last"] = [
                    "at": "2026-12-01T12:0\(minute):00Z",
                    "fromLoginId": returning ? "cred_personal_laptop" : "cred_work_laptop",
                    "toLoginId": returning ? "cred_work_laptop" : "cred_personal_laptop",
                    "reason": returning ? "Work has allowance again." : "Limit reached.",
                ]
            }
            return try demo.state()
        }
        let history = try switched(1)
        await alerts.receive(history)
        demo.edit("machines", where: { $0["id"] as? String == laptop }) { machine in
            machine["logins"] = (machine["logins"] as! [Demo.Object]).map { login in
                var login = login
                if login["integration"] as? String == "anthropic" { login["active"] = login["label"] as? String == "Work" }
                return login
            }
        }
        await alerts.receive(try demo.state())
        #expect(sent.isEmpty)
        let next = try switched(2)
        await alerts.receive(next)
        await alerts.receive(history)
        await alerts.receive(next)
        await alerts.receive(try switched(3, returning: true))
        #expect(sent == [
            "Claude failover on Laptop: Switched from Work to Personal. Limit reached.",
            "Claude failover on Laptop: Switched from Personal to Work. Work has allowance again.",
        ])
        await alerts.set(false)
        let muted = try switched(4)
        await alerts.receive(muted)
        await alerts.set(true)
        await alerts.receive(muted)
        #expect(sent.count == 2)
    }

    @Test func eachSignInAlertsOnceWhenItIsAboutToEndAndOnceWhenItHas() async throws {
        let suite = "tally-mac-tests-\(UUID().uuidString)", defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var sent: [String] = []
        let system = AccountNotifications.System(request: { true }, denied: { false }, post: { sent.append("\($0): \($1)") })
        func state(_ notice: String?, ended: Bool = false) throws -> TallyState {
            var demo = try Demo()
            demo.edit("machines") { machine in
                machine["logins"] = (machine["logins"] as! [Demo.Object]).map { login in
                    let isMeant = login["id"] as? String == "cred_work_laptop"
                    return login.merging(["needsSignIn": isMeant && ended, "notice": isMeant ? notice as Any? ?? NSNull() : NSNull()]) { $1 }
                }
            }
            return try demo.state()
        }
        let alerts = AccountNotifications(defaults: defaults, system: system)
        await alerts.set(true)
        await alerts.receive(try state(nil))
        await alerts.receive(try state("Work ends in days."))
        await alerts.receive(try state("Work ends tomorrow."))
        let restarted = AccountNotifications(defaults: defaults, system: system)
        await restarted.receive(try state("Work ends tomorrow."))
        #expect(sent == ["Claude sign-in on Laptop: Work ends in days."])
        await restarted.receive(try state("Work has ended.", ended: true))
        await restarted.receive(try state("Work has ended.", ended: true))
        #expect(sent.dropFirst() == ["Claude sign-in on Laptop: Work has ended."])
        // A new sign-in starts over.
        await restarted.receive(try state(nil))
        await restarted.receive(try state("Work ends in days."))
        #expect(sent.count == 3)
    }

    @Test func notificationsReflectChangesInSystemSettings() async {
        let suite = "tally-mac-tests-\(UUID().uuidString)", defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let alerts = AccountNotifications(defaults: defaults, system: .init(request: { false }, denied: { false }, post: { _, _ in }))
        await alerts.set(true)
        #expect(alerts.isBlocked)
        await alerts.readPermission()
        #expect(alerts.isOn && !alerts.isBlocked)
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
