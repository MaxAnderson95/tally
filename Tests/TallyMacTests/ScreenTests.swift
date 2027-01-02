import AppKit
import SwiftUI
import Testing
@testable import TallyClient
@testable import TallyMac
@testable import TallyService

private let laptop = "machine_laptop", devbox = "machine_devbox"

/// As long as the server allows.
private let longName = "Maximilian’s 16-inch MacBook Pro on the desk in the north office"

private extension TallyState {
    func id(_ name: String, _ provider: Integration) -> Subscription.ID { subscriptions.first { $0.name == name && $0.provider == provider }!.id }
}

/// Draws every screen into `TALLY_SHOTS`, for looking at a change of style without opening a window.
@MainActor @Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["TALLY_SHOTS"] != nil))
struct Shots {
    private let folder = URL(filePath: ProcessInfo.processInfo.environment["TALLY_SHOTS"] ?? "")
    private let small = Theme.settingsMinimum

    /// Draws one state in light and dark.
    private func shoot(_ name: String, _ change: (inout Demo) -> Void = { _ in }, _ show: (Stage, Bool) async throws -> Void) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for dark in [false, true] {
            var demo = try Demo()
            change(&demo)
            let stage = try Stage(demo)
            defer { stage.cleanUp() }
            try await show(stage, dark)
            try #require(stage.picture().representation(using: .png, properties: [:])).write(to: folder.appending(path: "\(name)-\(dark ? "dark" : "light").png"))
        }
    }

    @Test func menuBar() async throws {
        try await shoot("menubar") { stage, dark in
            let state = try #require(stage.session.state)
            let five = [state.id("Personal", .anthropic), state.id("Work", .anthropic), state.id("Personal", .openAI), state.id("Go", .openCodeGo), state.id("Grok", .xAI)]
            /// The state with these pins, one of them perhaps without a reading.
            func pinned(_ ids: [Subscription.ID], without missing: [Subscription.ID] = []) throws -> TallyState {
                var demo = try Demo()
                demo.set("pins", ids)
                demo.edit("subscriptions", where: { missing.contains($0["id"] as! String) }) {
                    $0["reading"] = ["observedAt": NSNull(), "nextAttemptAt": NSNull(), "stale": true, "error": NSNull()]
                    $0["usage"] = NSNull()
                }
                return try demo.state()
            }
            let rows: [(String, TallyState?)] = try [
                ("No pins", pinned([])), ("1 pin", pinned([five[0]])), ("2 pins", pinned(Array(five.prefix(2)))), ("3 pins", pinned(Array(five.prefix(3)))), ("4 pins", pinned(Array(five.prefix(4)))),
                ("5 pins", pinned(five)), ("Connecting", nil), ("Loading", pinned(Array(five.prefix(3)), without: five)),
                ("One missing", pinned(Array(five.prefix(3)), without: [five[1]])), ("Connection lost", pinned(Array(five.prefix(3))).stale),
                ("Failed, API key", pinned([five[0], state.id("Old key", .openCodeGo), state.id("Company API", .anthropic)])),
            ]
            let view = Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                ForEach(rows, id: \.0) { name, state in
                    GridRow { Text(name).font(.caption2); MenuBarLabel(state: state, now: stage.session.now).border(.primary.opacity(0.15)) }
                }
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading).background(dark ? Color(white: 0.16) : Color(white: 0.93))
            await stage.show(view, size: CGSize(width: 440, height: 360), dark: dark)
        }
    }

    @Test func popover() async throws {
        try await shoot("popover-home-two-machines-urgent-row") { stage, dark in
            stage.update = "2.1.0"
            await stage.showPopover(dark: dark)
        }
        try await shoot("popover-home-one-machine") { demo in
            let state = demo.json["state"] as! Demo.Object
            demo.set("machines", Array((state["machines"] as! [Any]).prefix(1)))
        } _: { stage, dark in await stage.showPopover(dark: dark) }
        try await shoot("popover-home-offline-machine") { demo in
            demo.edit("machines", where: { $0["id"] as? String == devbox }) { $0["connection"] = "offline" }
            demo.edit("subscriptions", where: { ["Work", "Grok"].contains($0["name"] as? String) }) { subscription in
                var reading = subscription["reading"] as! Demo.Object
                reading["stale"] = true
                subscription["reading"] = reading
            }
        } _: { stage, dark in await stage.showPopover(dark: dark) }
        try await shoot("popover-home-empty") { demo in
            let state = demo.json["state"] as! Demo.Object
            demo.set("machines", Array((state["machines"] as! [Any]).prefix(1)))
            demo.edit("machines") { ($0["logins"], $0["failover"]) = ([], []) }
            demo.set("subscriptions", [])
            demo.set("pins", [])
        } _: { stage, dark in await stage.showPopover(dark: dark) }
        // One subscription behind a Go login and a Console login: each row carries its own login's mark.
        try await shoot("popover-home-opencode-console") { demo in
            let state = demo.json["state"] as! Demo.Object
            let go = (state["subscriptions"] as! [Demo.Object]).first { $0["name"] as? String == "Go" }!["id"]!
            demo.edit("machines", where: { $0["id"] as? String == devbox }) { machine in
                machine["logins"] = (machine["logins"] as! [Demo.Object]).map { login in
                    var login = login
                    if login["integration"] as? String == "opencode-go" { (login["integration"], login["label"], login["subscriptionId"]) = ("opencode", "Go", go) }
                    return login
                }
            }
        } _: { stage, dark in await stage.showPopover(dark: dark) }
        // What Max uses on both machines: Claude and OpenCode Go with three limits, ChatGPT and Grok with one.
        for (name, height) in [("", Theme.popover.height), ("-in-full", 1420)] {
            try await shoot("popover-home-four-providers\(name)") { demo in
                demo.edit("subscriptions", where: { $0["provider"] as? String == "openai" }) { subscription in
                    var usage = subscription["usage"] as! Demo.Object
                    usage["windows"] = (usage["windows"] as! [Demo.Object]).filter { $0["label"] as? String == "Weekly" }
                    subscription["usage"] = usage
                }
                demo.edit("subscriptions", where: { $0["name"] as? String == "Go" }) { subscription in
                    var usage = subscription["usage"] as! Demo.Object
                    usage["windows"] = (usage["windows"] as! [Demo.Object]).map { $0.merging(["remainingPercent": 100]) { $1 } }
                    subscription["usage"] = usage
                }
                let machines = (demo.json["state"] as! Demo.Object)["machines"] as! [Demo.Object]
                func login(_ integration: String) -> Demo.Object { machines.flatMap { $0["logins"] as! [Demo.Object] }.first { $0["integration"] as? String == integration }! }
                let go = login("opencode-go"), grok = login("xai")
                demo.edit("machines") { machine in
                    machine["logins"] = (machine["logins"] as! [Demo.Object]).filter { !["opencode-go", "opencode", "xai"].contains($0["integration"] as? String) } + [go, grok]
                }
            } _: { stage, dark in await stage.showPopover(size: CGSize(width: 416, height: height), dark: dark) }
        }
        // Taller than the real popover, to show the accounts that no machine uses.
        try await shoot("popover-home-all-accounts") { stage, dark in await stage.showPopover(size: CGSize(width: 416, height: 1420), dark: dark) }
        try await shoot("popover-connecting") { stage, dark in
            (stage.tally.state, stage.tally.client, stage.tally.connection) = (nil, nil, .connecting)
            await stage.showPopover(dark: dark)
        }
        try await shoot("popover-server-needs-approval") { stage, dark in
            (stage.tally.state, stage.tally.client, stage.tally.connection) = (nil, nil, .lost(TallyError(.unreachable, "")))
            stage.service.status = .needsApproval
            await stage.showPopover(dark: dark)
        }
        try await shoot("popover-connection-lost") { stage, dark in
            stage.tally.connection = .lost(TallyError(.unreachable, "The connection ended."))
            await stage.showPopover(dark: dark)
        }
        try await shoot("popover-read-only") { stage, dark in
            stage.tally.client = Client(id: "wall", name: "Mac", access: .read, createdAt: nil, machineId: nil)
            await stage.showPopover(dark: dark)
        }
        try await shoot("popover-long-names") { demo in
            demo.edit("machines") { machine in
                machine["name"] = longName
                machine["logins"] = (machine["logins"] as! [Demo.Object]).map { login in
                    var login = login
                    login["label"] = "maximilian.anderson+\(login["label"]!)@engineering.example.com"
                    return login
                }
            }
            demo.edit("subscriptions") { $0["name"] = "maximilian.anderson+\($0["name"]!)@engineering.example.com" }
        } _: { stage, dark in await stage.showPopover(dark: dark) }
    }

    @Test func antigravity() async throws {
        try await shoot("popover-antigravity", { $0.antigravityAccounts() }) { stage, dark in
            await stage.showPopover(dark: dark)
        }
        try await shoot("popover-antigravity-details", { $0.antigravityAccounts() }) { stage, dark in
            stage.popover.open(.account("research"))
            await stage.showPopover(dark: dark)
        }
        try await shoot("settings-antigravity", { $0.antigravityAccounts() }) { stage, dark in
            stage.settings.pane = .accounts
            await stage.showSettings(dark: dark)
        }
    }

    @Test func sleepingFailover() async throws {
        try await shoot("popover-failover-sleeping", { $0.sleepFailover() }) { stage, dark in
            await stage.showPopover(dark: dark)
        }
        try await shoot("settings-failover-sleeping", { $0.sleepFailover() }) { stage, dark in
            stage.settings.pane = .machines
            stage.settings.openRules = [.init(machine: laptop, integration: .anthropic)]
            await stage.showSettings(size: small, dark: dark)
        }
    }

    @Test func popoverPages() async throws {
        try await shoot("popover-chooser") { stage, dark in
            stage.popover.open(.chooser(.init(machine: laptop, integration: .anthropic)))
            await stage.showPopover(dark: dark)
        }
        try await shoot("popover-details") { stage, dark in
            stage.popover.open(.account(stage.session.state!.id("Personal", .openAI)))
            await stage.showPopover(dark: dark)
        }
        try await shoot("popover-details-low") { stage, dark in
            stage.popover.open(.account(stage.session.state!.id("Work", .anthropic)))
            await stage.showPopover(dark: dark)
        }
        try await shoot("popover-details-pins") { stage, dark in
            stage.popover.open(.account(stage.session.state!.id("Side project", .anthropic)))
            await stage.showPopover(dark: dark)
        }
        try await shoot("popover-chooser-signed-out") { stage, dark in
            stage.popover.open(.chooser(.init(machine: devbox, integration: .anthropic)))
            await stage.showPopover(dark: dark)
        }
        try await shoot("popover-chooser-active-signed-out") { stage, dark in
            stage.popover.open(.chooser(.init(machine: devbox, integration: .openCodeGo)))
            await stage.showPopover(dark: dark)
        }
        try await shoot("popover-details-signed-out") { stage, dark in
            stage.popover.open(.account(stage.session.state!.id("Personal", .anthropic)))
            await stage.showPopover(dark: dark)
        }
        try await shoot("popover-key-confirmation") { stage, dark in
            stage.popover.open(.chooser(.init(machine: laptop, integration: .anthropic)))
            stage.popover.dialog = .useKey(laptop, "cred_api_laptop")
            await stage.showPopover(dark: dark)
        }
        try await shoot("popover-undo") { stage, dark in
            stage.session.notice = .init(message: "Laptop switched to Personal", undo: .init(machine: laptop, previous: "cred_work_laptop", current: "cred_personal_laptop"))
            await stage.showPopover(dark: dark)
        }
        try await shoot("popover-error") { stage, dark in
            stage.session.notice = .init(message: "Devbox did not answer. It may still have switched; look again in a moment.", isError: true)
            await stage.showPopover(dark: dark)
        }
    }

    @Test func settings() async throws {
        for (suffix, size) in [("840x620", Theme.settings), ("680x480", small)] {
            for pane in Navigator.Pane.allCases {
                try await shoot("settings-\(pane.rawValue.lowercased())-\(suffix)") { stage, dark in
                    stage.settings.pane = pane
                    await stage.showSettings(size: size, dark: dark)
                }
            }
            try await shoot("settings-account-\(suffix)") { stage, dark in
                stage.settings.pane = .accounts
                stage.settings.open(.account(stage.session.state!.id("Work", .anthropic)))
                await stage.showSettings(size: size, dark: dark)
            }
            try await shoot("settings-failover-error-\(suffix)", failing) { stage, dark in
                stage.settings.pane = .machines
                stage.settings.openRules = [.init(machine: laptop, integration: .anthropic)]
                await stage.showSettings(size: size, dark: dark)
            }
        }
    }

    /// Everything one page holds, in a window as tall as the page.
    @Test func tallPages() async throws {
        let tall = CGSize(width: 840, height: 1500)
        try await shoot("settings-account-all-controls") { demo in
            demo.edit("subscriptions", where: { $0["name"] as? String == "Work" }) { subscription in
                subscription["warmup"] = ["enabled": true, "model": "claude-haiku-demo", "startTime": "07:00", "machineId": devbox, "nextAt": "2026-12-26T12:00:00Z",
                                          "lastAttemptAt": "2026-12-25T12:00:04Z", "message": "Waiting for the 5-hour window to end.", "needsAttention": false]
                subscription["merged"] = [["id": "sub_old", "name": "Work (old login)"]]
            }
        } _: { stage, dark in
            stage.settings.pane = .accounts
            stage.settings.open(.account(stage.session.state!.id("Work", .anthropic)))
            await stage.showSettings(size: tall, dark: dark)
            await stage.press("Warm-ups: on")
            await stage.press("Same account")
        }
        try await shoot("settings-account-banked-resets") { stage, dark in
            stage.settings.pane = .accounts
            stage.settings.open(.account(stage.session.state!.id("Personal", .openAI)))
            await stage.showSettings(dark: dark)
            await stage.press("Show 2 banked resets")
        }
        try await shoot("settings-machines-failover-all", failing) { stage, dark in
            stage.settings.pane = .machines
            stage.settings.openRules = [.init(machine: laptop, integration: .anthropic)]
            await stage.showSettings(size: tall, dark: dark)
        }
        try await shoot("settings-machines-failover-signed-out") { stage, dark in
            stage.settings.pane = .machines
            stage.settings.openRules = [.init(machine: devbox, integration: .openCodeGo)]
            await stage.showSettings(size: tall, dark: dark)
        }
        try await shoot("settings-machines-failover-invalid-limit") { stage, dark in
            stage.settings.pane = .machines
            stage.settings.openRules = [.init(machine: laptop, integration: .anthropic)]
            await stage.showSettings(dark: dark)
            await stage.type("80", into: "Switch at, percent left")
        }
        try await shoot("settings-activity-30-days-by-model") { stage, dark in
            // A menu cannot open offscreen, so this shows the pane alone with its choices made.
            let pane = VStack(spacing: 0) { ActivityPane(state: stage.session.state!, range: .month, grouping: .model) }
                .environment(\.contentWidth, 624).environment(stage.session).environment(stage.settings).symbolRenderingMode(.monochrome).background(Theme.page)
            await stage.show(pane, size: CGSize(width: 672, height: 860), dark: dark)
        }
        try await shoot("settings-machines-long-names") { demo in
            demo.edit("machines") { ($0["name"], $0["icon"]) = (longName, "cloud") }
            demo.json["clients"] = ["clients": [["id": "client_devbox", "name": "Devbox", "access": "full", "createdAt": "2026-12-25T12:00:00Z", "machineId": devbox]]]
        } _: { stage, dark in
            stage.settings.pane = .machines
            await stage.showSettings(size: CGSize(width: 680, height: 900), dark: dark)
        }
        try await shoot("settings-account-long-machine-names") { demo in
            demo.edit("machines") { $0["name"] = longName }
        } _: { stage, dark in
            stage.settings.pane = .accounts
            stage.settings.open(.account(stage.session.state!.id("Work", .anthropic)))
            await stage.showSettings(size: small, dark: dark)
        }
        try await shoot("settings-machines-offline") { demo in
            demo.edit("machines", where: { $0["id"] as? String == devbox }) { machine in
                machine["connection"] = "offline"
                machine["lastSeenAt"] = "2026-12-25T20:10:00Z"
                machine["problem"] = ["code": "unreachable", "message": "Devbox does not answer at https://devbox.example.com."]
            }
        } _: { stage, dark in
            stage.settings.pane = .machines
            await stage.showSettings(size: CGSize(width: 840, height: 900), dark: dark)
        }
    }

    private func failing(_ demo: inout Demo) {
        demo.editRule("anthropic", on: laptop) { rule in
            (rule["enabled"], rule["loginIds"], rule["nextLoginId"]) = (true, ["cred_side_laptop", "cred_work_laptop", "cred_api_laptop"], "cred_side_laptop")
            rule["last"] = ["at": "2026-12-25T19:42:00Z", "fromLoginId": "cred_work_laptop", "toLoginId": "cred_personal_laptop", "reason": "Work had 2% left in its 5-hour window."]
            rule["problem"] = ["code": "switch_failed", "message": "OpenCode did not accept the switch to Side project. Tally tries again in a minute."]
        }
    }

    @Test func dialogs() async throws {
        let dialogs: [(String, Navigator.Dialog)] = [
            ("link", .link), ("connect", .connect), ("unlink", .unlink(devbox)), ("revoke", .revoke("client_phone", name: "Max’s iPhone")),
        ]
        try await shoot("dialog-name-and-icon") { stage, dark in await stage.showDialog(.profile(laptop), dark: dark) }
        for (name, dialog) in [("name-and-icon", Navigator.Dialog.profile(laptop)), ("unlink", .unlink(devbox)), ("use-key", .useKey(laptop, "cred_api_laptop"))] {
            try await shoot("dialog-\(name)-long-names", { $0.edit("machines") { $0["name"] = longName } }) { stage, dark in await stage.showDialog(dialog, dark: dark) }
        }
        for (name, dialog) in dialogs {
            try await shoot("dialog-\(name)") { stage, dark in await stage.showDialog(dialog, dark: dark) }
        }
        try await shoot("dialog-spend-reset") { stage, dark in
            let id = stage.session.state!.id("Personal", .openAI)
            let choice = Navigator.ResetChoice(id: "credit_1", machine: laptop, title: "Usage reset", expiry: "Expires Jan 11, 2027 at 10:30 AM")
            await stage.showDialog(.spendReset(id, credit: choice), dark: dark)
        }
        try await shoot("dialog-pair") { stage, dark in await stage.showDialog(.pair, dark: dark) }
        try await shoot("dialog-pair-code") { stage, dark in
            await stage.showDialog(.pair, dark: dark)
            await stage.press("Create code")
        }
    }

    @Test func serverStates() async throws {
        let log = URL.homeDirectory.appending(path: ".local/state/tally/server.log")
        let states: [(String, LocalService.Status)] = [
            ("starting", .starting), ("off", .off), ("needs-approval", .needsApproval), ("port-taken", .portTaken(by: "node (process 4121)")), ("misplaced", .misplaced),
            ("failing", .failing(log: log)), ("refused", .refused("Operation not permitted")),
        ]
        for (name, status) in states {
            try await shoot("server-\(name)") { stage, dark in
                stage.service.status = status
                stage.service.isOn = status != .off
                (stage.tally.state, stage.tally.client) = (nil, nil)
                stage.tally.connection = .lost(TallyError(.unreachable, "Tally’s server on this Mac does not answer."))
                await stage.showSettings(dark: dark)
            }
        }
        try await shoot("server-started-outside") { stage, dark in
            stage.service.status = .portTaken(by: "tally (process 812)")
            await stage.showSettings(dark: dark)
        }
        try await shoot("server-remote-signed-out") { stage, dark in
            stage.tally.server = .remote(URL(string: "https://devbox.example.com")!)
            (stage.tally.state, stage.tally.client, stage.tally.connection) = (nil, nil, .signedOut)
            await stage.showSettings(dark: dark)
        }
    }
}
