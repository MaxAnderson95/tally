import Foundation
import Testing
@testable import TallyClient
@testable import TallyMac

/// Uses the real controls against a running `tally-demo`, whose address is in `TALLY_DEMO_URL`. The demo must be fresh.
@MainActor @Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["TALLY_DEMO_URL"] != nil))
struct LiveTests {
    private let laptop = "machine_laptop", devbox = "machine_devbox"

    private func live(_ test: (Stage) async throws -> Void) async throws {
        let url = try #require(ProcessInfo.processInfo.environment["TALLY_DEMO_URL"].flatMap(URL.init(string:)))
        let stage = try Stage(Demo(), live: url)
        defer { stage.tally.stop(); stage.cleanUp() }
        for _ in 0..<200 where !stage.tally.canChange { try await Task.sleep(for: .milliseconds(20)) }
        #expect(stage.tally.canChange)
        try await test(stage)
    }

    private func active(_ stage: Stage, on machine: Machine.ID, _ integration: Integration = .anthropic) -> String? {
        stage.session.state?.machine(machine)?.logins.first { $0.active && $0.integration == integration }?.label
    }

    private func id(_ stage: Stage, _ name: String, _ provider: Integration = .anthropic) throws -> Subscription.ID {
        try #require(stage.session.state?.subscriptions.first { $0.name == name && $0.provider == provider }).id
    }

    @Test func switchesAndUndoes() async throws {
        try await live { stage in
            await stage.showPopover()
            #expect(active(stage, on: devbox) == "Work")
            await stage.press("Use another account for Claude on Devbox")
            await stage.press("Use Personal on Devbox")
            await stage.wait("the switch") { active(stage, on: devbox) == "Personal" && stage.session.notice != nil }
            #expect(stage.session.notice?.message == "Devbox switched to Personal")
            await stage.press("Undo")
            await stage.wait("the undo") { active(stage, on: devbox) == "Work" }
            #expect(stage.session.undoTarget == nil)

            // An API key asks first, and nothing offers to go back to one.
            stage.popover.open(.chooser(.init(machine: laptop, integration: .anthropic)))
            await stage.settle()
            await stage.press("Use Company API on Laptop")
            #expect(active(stage, on: laptop) == "Personal")
            await stage.press("Use API key")
            await stage.wait("the key") { active(stage, on: laptop) == "Company API" && stage.popover.path.isEmpty }
            stage.popover.open(.chooser(.init(machine: laptop, integration: .anthropic)))
            await stage.settle()
            await stage.press("Use Personal on Laptop")
            await stage.wait("the switch back") { active(stage, on: laptop) == "Personal" && stage.popover.path.isEmpty }
            #expect(stage.session.notice?.undo == nil)
        }
    }

    @Test func pinsColorsWarmupsAndResets() async throws {
        try await live { stage in
            let work = try id(stage, "Work")
            let pins = try #require(stage.session.state?.pins)
            stage.settings.pane = .accounts
            stage.settings.open(.account(work))
            await stage.showSettings(size: CGSize(width: 840, height: 1600))
            await stage.press("Sky")
            await stage.wait("the color") { stage.session.state?.subscription(work)?.color == 5 }
            await stage.press("Move Work right")
            await stage.wait("the move") { stage.session.state?.pins.firstIndex(of: work) == 1 }
            await stage.press("Pin to menu bar")
            await stage.wait("the pin to go") { stage.session.state?.pins.contains(work) == false }
            await stage.press("Pin to menu bar")
            await stage.wait("the pin") { stage.session.state?.pins == pins.filter { $0 != work } + [work] }

            await stage.press("Warm-ups: off")
            await stage.wait("the models") { stage.spoken.contains { $0.contains("(demo)") } }
            await stage.press("Turn on warm-ups")
            await stage.wait("warm-ups") { stage.session.state?.subscription(work)?.warmup?.settings.enabled == true }
            await stage.press("Turn off")
            await stage.wait("no warm-ups") { stage.session.state?.subscription(work)?.warmup?.settings.enabled != true }
            stage.settings.home()

            // The demo's credits are made up. The second one never gets a clear answer.
            let chat = try id(stage, "Personal", .openAI)
            stage.settings.open(.account(chat))
            await stage.settle()
            await stage.press("Show 2 banked resets")
            await stage.wait("the credits") { stage.spoken.contains("Use reset") }
            await stage.press("Use reset")
            await spend(stage)
            await stage.wait("the reset") { stage.session.state?.subscription(chat)?.lastReset?.state == .confirmed }
            let choice = Navigator.ResetChoice(id: "credit_2", machine: laptop, title: "Usage reset", expiry: "Expiry unknown")
            stage.settings.dialog = .spendReset(chat, credit: choice)
            await spend(stage)
            await stage.wait("the unclear reset") { stage.session.state?.subscription(chat)?.lastReset?.state == .unknown }
            await stage.showSettings(size: CGSize(width: 840, height: 1600))
            await stage.press("Acknowledge unknown outcome")
            await stage.wait("the acknowledgement") { stage.session.state?.subscription(chat)?.lastReset?.acknowledged == true }
        }
    }

    /// Answers the open question, which is a sheet that a window on no screen does not show.
    private func spend(_ stage: Stage) async {
        guard let dialog = stage.settings.dialog else {
            Issue.record("Nothing asked")
            return
        }
        await stage.showDialog(dialog)
        await stage.press("Spend one reset")
        await stage.wait("an answer") { stage.settings.dialog == nil }
        await stage.showSettings(size: CGSize(width: 840, height: 1600))
    }

    @Test func savesFailover() async throws {
        try await live { stage in
            let slot = Slot.ID(machine: laptop, integration: .anthropic)
            try await stage.tally.setFailover(.init(enabled: false, thresholdPercent: 2, loginIds: ["cred_work_laptop", "cred_side_laptop"]), for: .anthropic, on: laptop)
            stage.settings.pane = .machines
            stage.settings.openRules = [slot]
            await stage.showSettings(size: CGSize(width: 840, height: 1600))
            await stage.press("Automatic failover")
            await stage.press("Move Side project up")
            #expect(stage.spoken.contains { $0.contains("Unsaved") })
            await stage.press("Save failover")
            await stage.wait("the rule") { stage.session.state?.machine(laptop)?.failover.first { $0.integration == .anthropic }?.settings.enabled == true }
            let rule = try #require(stage.session.state?.machine(laptop)?.failover.first { $0.integration == .anthropic })
            #expect(rule.settings.loginIds == ["cred_side_laptop", "cred_work_laptop"])
            #expect(rule.nextLoginId == "cred_side_laptop")
            await stage.settle()
            #expect(stage.spoken.contains { $0.contains("At 2%, try Side project") })
            await stage.type("80", into: "Switch at, percent left")
            #expect(stage.spoken.contains("Enter a number from 0 to 50."))

            try await stage.tally.activate("cred_side_laptop", on: laptop)
            let wake = "Wake now for Claude failover on Laptop"
            await stage.wait("sleeping failover") { stage.canPress(wake) }
            #expect(stage.spoken.contains { $0.contains("Failover sleeping until ") })
            await stage.press(wake)
            await stage.wait("failover to wake") { !stage.spoken.contains(wake) }
            let awake = try #require(stage.session.state?.machine(laptop)?.failoverRule(for: .anthropic))
            #expect(awake.sleepingUntil == nil && awake.settings == rule.settings)
            #expect(stage.spoken.contains("Enter a number from 0 to 50."))
        }
    }

    @Test func pairsLinksAndShowsActivity() async throws {
        try await live { stage in
            await stage.showDialog(.pair)
            await stage.press("Create code")
            await stage.wait("the code") { stage.spoken.contains { $0.hasPrefix("Pairing code: ") } }
            let code = try #require(stage.spoken.first { $0.hasPrefix("Pairing code: ") }).replacing("Pairing code: ", with: "").replacing(" ", with: "")
            let guest = try Stage(Demo(), live: stage.tally.localAddress)
            defer { guest.tally.stop(); guest.cleanUp() }
            try await guest.tally.pair(with: .remote(stage.tally.localAddress), code: code, name: "Guest")
            await guest.showPopover()
            await guest.wait("the guest") { guest.session.isReadOnly && guest.session.state != nil && !guest.session.isLost }
            #expect(guest.spoken.contains("Read-only"))
            await #expect(throws: TallyError.self) { try await guest.tally.refresh() }

            stage.settings.pane = .machines
            await stage.showSettings(size: CGSize(width: 840, height: 1200))
            await stage.wait("the client") { stage.spoken.contains("Revoke access for Guest") }
            let client = try #require(try await stage.tally.clients().first { $0.name == "Guest" })
            stage.settings.dialog = .revoke(client.id, name: "Guest")
            await stage.showDialog(.revoke(client.id, name: "Guest"))
            await stage.press("Revoke access")
            await stage.wait("the end of its access") { stage.settings.dialog == nil }
            #expect(try await !stage.tally.clients().contains { $0.name == "Guest" })

            await stage.showDialog(.unlink(devbox))
            await stage.press("Unlink machine")
            await stage.wait("Devbox to go") { stage.session.state?.machines.count == 1 }

            // The demo serves its second machine on the next port.
            let address = "http://127.0.0.1:\(try #require(stage.tally.localAddress.port) + 1)"
            let other = try Stage(Demo(), live: URL(string: address))
            defer { other.tally.stop(); other.cleanUp() }
            await other.showPopover()
            await other.wait("Devbox itself") { other.tally.canChange }
            let link = try await other.tally.pairingCode(access: .full)
            stage.settings.dialog = .link
            await stage.showDialog(.link)
            await stage.type(address, into: "https://devbox.example.com")
            await stage.type("WRONG-CODE", into: "ABCD-2345")
            await stage.press("Link machine")
            await stage.wait("the refusal") { stage.session.notice?.isError == true }
            #expect(stage.settings.dialog == .link)
            await stage.type(link.code, into: "ABCD-2345")
            await stage.press("Link machine")
            await stage.wait("the link") { stage.session.state?.machines.count == 2 && stage.settings.dialog == nil }

            stage.settings.pane = .activity
            await stage.showSettings()
            await stage.wait("activity") { stage.spoken.contains { $0.hasPrefix("Total tokens") && $0 != "Total tokens: 0" } }
        }
    }

    @Test func renamesMachines() async throws {
        try await live { stage in
            stage.settings.pane = .machines
            // Devbox is linked, so its new name has to travel.
            for (id, original, icon) in [(devbox, "Devbox", MachineIcon.cloud), (laptop, "Laptop", .workstation)] {
                await stage.showSettings(size: CGSize(width: 840, height: 1200))
                await stage.press("Edit the name and icon of \(original)")
                #expect(stage.settings.dialog == .profile(id))
                await stage.showDialog(.profile(id))
                await stage.type("Friendly \(original)", into: "Name")
                await stage.press(try #require(MachineIcon.choices.first { $0.icon == icon }).name)
                await stage.press("Save")
                await stage.wait("the new name") { stage.session.state?.machine(id)?.name == "Friendly \(original)" && stage.settings.dialog == nil }
                #expect(stage.session.state?.machine(id)?.icon == icon)
                await stage.showSettings(size: CGSize(width: 840, height: 1200))
                #expect(stage.spoken.contains { $0.hasPrefix("\(original) / ") })

                await stage.showDialog(.profile(id))
                await stage.type("", into: "Name")
                await stage.press("Save")
                await stage.wait("the default name") { stage.session.state?.machine(id)?.name == original }
            }
        }
    }

    @Test func refreshes() async throws {
        try await live { stage in
            await stage.showPopover()
            await stage.press("Refresh usage")
            await stage.wait("the refresh") { stage.session.notice?.message == "Usage refreshed" }
        }
    }
}
