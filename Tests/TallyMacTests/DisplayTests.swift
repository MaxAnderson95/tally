import AppKit
import SwiftUI
import Testing
@testable import TallyClient
@testable import TallyMac
@testable import TallyService

// The tests of web/test/quota.test.ts, connections.test.ts and activity.test.ts, so both clients keep the same rules.

private let start = Date(timeIntervalSince1970: 0)
private func at(_ minutes: Double) -> Date { start.addingTimeInterval(minutes * 60) }

private func window(_ left: Double?, out: Double? = nil, resets: Double = 130, id: String = UUID().uuidString, seconds: Double? = nil, overview: Bool = true) -> QuotaWindow {
    QuotaWindow(id: id, label: id, scope: .account, overview: overview, durationSeconds: seconds, usedPercent: nil, remainingPercent: left,
                resetsAt: at(resets), observedAt: nil, resetPassed: false, runsOutAt: out.map(at))
}

private func subscription(_ id: String, _ windows: QuotaWindow..., provider: Integration = .anthropic, kind: Subscription.Kind = .subscription,
                          stale: Bool = false, plan: String? = nil) -> Subscription {
    Subscription(id: id, provider: provider, kind: kind, name: id, identified: true, plan: plan,
                 usage: Usage(windows: windows, extraUsage: nil, credits: nil, resetsAvailable: nil),
                 reading: Reading(observedAt: nil, nextAttemptAt: nil, stale: stale, error: nil), color: 0, merged: [], warmup: nil, lastReset: nil)
}

private func login(_ id: String, _ integration: Integration = .anthropic, active: Bool = false, needsSignIn: Bool = false) -> Login {
    Login(id: id, subscriptionId: id, integration: integration, label: id, active: active, needsSignIn: needsSignIn, notice: nil)
}

private func machine(_ logins: Login..., connection: Machine.Connection = .local) -> Machine {
    Machine(id: "mac", name: "Mac", defaultName: "Mac", icon: .laptop, os: "darwin", version: "2.0.0", connection: connection, lastSeenAt: nil, problem: nil, openCode: .init(readAt: nil, error: nil),
            logins: logins, failover: [])
}

struct QuotaTests {
    private func quota(_ windows: QuotaWindow..., now: Date = start) -> Quota {
        var subscription = subscription("x")
        subscription = Subscription(id: "x", provider: .anthropic, kind: .subscription, name: "x", identified: true, plan: nil,
                                    usage: Usage(windows: windows, extraUsage: nil, credits: nil, resetsAvailable: nil), reading: subscription.reading, color: 0,
                                    merged: [], warmup: nil, lastReset: nil)
        return Quota(subscription, now: now)
    }

    @Test func everyLimitIsReadInTheServersOrder() {
        let all = quota(window(72, out: 5), window(0), window(12), window(55, overview: false))
        #expect(all.windows.map(\.percent) == ["72%", "0%", "12%", "55%"])
        #expect(all.windows.map(\.level) == [.risk, .low, .ok, .ok])
        #expect(all.windows.map(\.time) == ["out in 5m", "back in 2h 10m", "resets in 2h 10m", "resets in 2h 10m"])
        // Only a limit that runs out first has two times to tell.
        #expect(all.windows.map(\.resetTime) == ["resets in 2h 10m", nil, nil, nil])
        #expect(all.windows[0].spoken == "72% left, out in 5m, resets in 2h 10m")
        #expect(all.urgent)
    }

    @Test func passedLimitsCannotLookFresh() {
        let expired = WindowReading(window(90), now: at(130))
        #expect(expired.left == nil && expired.level == .old && expired.percent == "?")
        #expect(WindowReading(window(0), now: at(130)).time == "Reset passed")
    }

    @Test func oneTimeReflectsTheLimitingCondition() {
        let windows = [window(3, out: 5), window(0), window(23), window(61, resets: 4200)]
        #expect(windows.map { WindowReading($0, now: start).time } == ["out in 5m", "back in 2h 10m", "resets in 2h 10m", "resets in 2d 22h"])
        #expect(WindowReading(window(36, out: 10), now: start).level == .risk)
        #expect(WindowReading(window(36, out: 10), now: at(11)).time == "may be out")
        #expect(WindowReading(window(10), now: start).level == .low)
        #expect(WindowReading(window(0.4), now: start).percent == "<1%")
        #expect(!quota(window(11, out: 301)).urgent)
        #expect(quota(window(11, out: 300)).urgent)
    }

    @Test func datesUseLocalCalendarYears() throws {
        func day(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0) throws -> Date { try #require(Calendar.current.date(from: .init(year: year, month: month, day: day, hour: hour))) }
        let now = try day(2026, 12, 25, 10)
        #expect(localTime(now, now: now, sayToday: true).hasPrefix("today at "))
        #expect(localTime(now, now: now) == now.formatted(date: .omitted, time: .shortened))
        #expect(try !localTime(day(2026, 12, 26), now: now).contains("2026"))
        #expect(try localTime(day(2027, 1, 1), now: now).contains("2027"))
    }

    @Test func ranksByWeakestWindowWithinForecastClass() {
        let subscriptions = [subscription("low", window(99), window(14)), subscription("high", window(37)), subscription("risk", window(91, out: 8)),
                             subscription("empty", window(0)), subscription("unknown", window(nil)), subscription("key", kind: .apiKey)]
        let logins = subscriptions.map { login($0.id) }
        #expect(Candidate.ranked(logins, subscriptions, now: start).map(\.id) == ["high", "low", "risk", "empty", "unknown", "key"])
        let signedOut = logins.map { login($0.id, needsSignIn: $0.id == "high") }
        #expect(Candidate.ranked(signedOut, subscriptions, now: start).first?.id == "low")
    }

    private func slot(_ machine: Machine, _ subscriptions: Subscription...) -> Slot {
        Slot(machine, .anthropic, in: TallyState(machines: [machine], subscriptions: subscriptions), now: start)
    }

    @Test func pressesForASwitchOnlyWhenItClearlyHelps() {
        let logins = (login("now", active: true), login("other"))
        let low = subscription("now", window(8))
        #expect(slot(machine(logins.0, logins.1), low, subscription("other", window(60))).isUrgent)
        #expect(!slot(machine(logins.0, logins.1), subscription("now", window(11)), subscription("other", window(60))).isUrgent)
        #expect(!slot(machine(logins.0, logins.1), low, subscription("other", window(9))).isUrgent)
        #expect(!slot(machine(logins.0, logins.1), low, subscription("other", kind: .apiKey)).isUrgent)
        #expect(!slot(machine(logins.0, logins.1), subscription("now", window(8), stale: true), subscription("other", window(60))).isUrgent)
        #expect(slot(machine(logins.0, logins.1, connection: .offline), low, subscription("other", window(60))).best == nil)
    }
}

struct StaleStateTests {
    @Test func nothingCountsAsCurrentWithoutAConnectionExceptKeys() {
        let state = TallyState(machines: [], subscriptions: [subscription("a", window(3, out: 5)), subscription("k", kind: .apiKey)])
        #expect(state.stale.subscriptions.map(\.issue) == [.stale, nil])
        #expect(state.subscriptions.map(\.issue) == [nil, nil])
    }
}

struct PinTests {
    private func texts(_ subscription: Subscription) -> [String] { PinFigures(subscription, now: start).lines.map { $0.text + ($0.warns ? "!" : "") } }

    @Test func showsTheShortestWindowAboveTheLowestOther() {
        let hours = window(62, seconds: 18000), week = window(80, seconds: 604800), model = window(29, seconds: 604800)
        #expect(texts(subscription("x", week, model, hours)) == ["62%", "29%"])
        #expect(texts(subscription("x", week)) == ["80%"])
        #expect(texts(subscription("x", hours, window(5, overview: false))) == ["62%"])
    }

    @Test func marksWhatCannotBeTrusted() {
        #expect(texts(subscription("x", window(62, out: 20))) == ["62%!"])
        #expect(texts(subscription("x", window(62), stale: true)) == ["62%"])
        #expect(texts(subscription("x", window(62, out: 20), stale: true)) == ["62%"])
        #expect(texts(subscription("x", window(nil))) == ["?"])
        #expect(texts(subscription("x")) == ["?"])
        #expect(texts(subscription("x", kind: .apiKey)) == ["API"])
    }

    @MainActor private func width(_ pins: String..., accounts: [Subscription]) -> CGFloat {
        NSHostingView(rootView: MenuBarLabel(state: TallyState(machines: [], subscriptions: accounts, pins: pins), now: start)).fittingSize.width
    }

    @MainActor @Test func oneMenuBarItemGrowsWithEveryPinnedAccount() {
        let accounts = ["a", "b", "c"].map { subscription($0, window(62)) }
        let marks = width(accounts: accounts), one = width("a", accounts: accounts), two = width("a", "b", accounts: accounts), three = width("a", "b", "c", accounts: accounts)
        #expect(marks == 26)
        #expect(one > marks && two > one)
        #expect(abs((three - two) - (two - one)) < 0.5)
        // Four need to fit between a MacBook's notch and the items beside the clock, even when they are widest.
        for (hours, week) in [(window(58, out: 20, seconds: 18000), window(23, out: 20, seconds: 604800)), (window(100, seconds: 18000), window(100, seconds: 604800))] {
            #expect(width("1", "2", "3", "4", accounts: (1...4).map { subscription("\($0)", hours, week) }) <= 183)
        }
        // An account that is gone takes no room.
        #expect(width("a", "gone", accounts: accounts) == one)
    }

    @MainActor @Test func theTallyMarksStandInUntilAnAccountHasSomethingToShow() {
        func shown(_ accounts: Subscription..., pins: [String]) -> [String] { TallyState(machines: [], subscriptions: accounts, pins: pins).menuBarPins.map(\.id) }
        let loaded = subscription("loaded", window(62)), loading = subscription("loading"), old = subscription("old", window(62), stale: true)
        #expect(shown(loaded, pins: []) == [])
        #expect(shown(loading, pins: ["loading"]) == [])
        // One value is enough, and the pins keep their order.
        #expect(shown(loaded, loading, pins: ["loading", "loaded"]) == ["loading", "loaded"])
        #expect(shown(old, pins: ["old"]) == ["old"])
        #expect(shown(subscription("key", kind: .apiKey), pins: ["key"]) == ["key"])
        #expect(TallyState(machines: [], subscriptions: [loading], pins: ["loading"]).menuBarDescription(now: start) == "Tally")
        #expect(width("loading", accounts: [loading]) == 26)
    }

    @Test func theLastValuesStayWhenTheConnectionIsLost() throws {
        let lost = try Demo().state().stale
        #expect(!lost.menuBarPins.isEmpty)
        for pin in lost.menuBarPins where !pin.isKey { #expect(PinFigures(pin, now: lost.generatedAt).lines.allSatisfy { $0.level == .old && !$0.warns }) }
    }
}

struct WordTests {
    @Test func sameNameAndQuotaStillDistinguishTheTwoIntegrations() {
        let account = subscription("x", provider: .openCodeGo)
        #expect(account.source([login("x", .openCodeGo)]) == "OpenCode Go")
        #expect(account.source([login("x", .openCode)]) == "OpenCode Console")
        #expect(account.source([login("x", .openCodeGo), login("x", .openCode)]) == "OpenCode Go / OpenCode Console")
        #expect(Integration.openCode.connection(.apiKey) == "OpenCode API")
    }

    @Test func onlyConsoleLoginsMakeAnAccountCarryTheGeneralMark() {
        func state(_ logins: Integration...) -> TallyState {
            TallyState(machines: logins.map { machine(login("go", $0)) }, subscriptions: [subscription("go", provider: .openCodeGo)])
        }
        #expect(state(.openCode, .openCode).artwork(of: "go") == .openCode)
        #expect(state(.openCode, .openCodeGo).artwork(of: "go") == .openCodeGo)
        #expect(state().artwork(of: "go") == .openCodeGo)
    }

    @Test func everyMachineIconHasASymbol() {
        for icon in MachineIcon.choices.map(\.icon) { #expect(NSImage(systemSymbolName: Theme.Symbol.machine(icon), accessibilityDescription: nil) != nil) }
        #expect(Set(MachineIcon.choices.map { Theme.Symbol.machine($0.icon) }).count == 6)
        #expect(Theme.Symbol.machine(.init(rawValue: "hologram")) == Theme.Symbol.machine(.server))
    }

    @Test func aTagSaysWhatUsesAnAccount() {
        #expect(AccountUse(isActive: true, activePins: 2).text == "In use")
        #expect(AccountUse(isActive: false, activePins: 2).text == "2 active pins")
        #expect(AccountUse(isActive: false, activePins: 1).text == "1 active pin")
        #expect(AccountUse(isActive: false, activePins: 0).text == "Not in use")
    }

    @Test func aPinGoesInactiveAtFiveHoursAndReturnsWithANewMessage() throws {
        func reading(_ lastMessage: Date, now: Date) throws -> LoginPins {
            let pin = ThreadPin(sessionId: "ses_1", title: "", loginId: "work", activeAt: lastMessage, archived: false)
            return try #require(LoginPins.byLogin([pin], now: now)["work"])
        }
        #expect(try reading(start, now: at(300).addingTimeInterval(-0.001)).active.count == 1)
        let boundary = try reading(start, now: at(300))
        #expect(boundary.active.isEmpty && boundary.inactive.count == 1)
        #expect(try reading(at(301), now: at(302)).active.count == 1)
    }

    @Test func aPlanIsNotRepeated() {
        #expect(subscription("x", plan: "Max").sourceAndPlan("Claude") == "Claude / Max")
        #expect(subscription("x", plan: "Go").sourceAndPlan("OpenCode Go") == "OpenCode Go")
        #expect(subscription("x", plan: "SuperGrok").caption(label: "Grok", source: "Grok") == "SuperGrok")
        #expect(subscription("x", plan: "Max").caption(label: "Work", source: "Claude") == "Claude")
    }

    /// The server works out the next account; the summary only names it.
    @Test func failoverSummaryNamesTheServersChoice() throws {
        func summary(enabled: Bool, next: String?, sleepingUntil: Date? = nil) throws -> String {
            var demo = try Demo()
            demo.editRule("anthropic", on: "machine_laptop") {
                ($0["enabled"], $0["nextLoginId"], $0["sleepingUntil"]) = (enabled, next ?? NSNull(), sleepingUntil?.ISO8601Format() ?? NSNull())
            }
            let state = try demo.state()
            return state.failoverSummary(.anthropic, on: state.machines[0], now: start)
        }
        #expect(try summary(enabled: false, next: nil) == "Failover off")
        #expect(try summary(enabled: true, next: nil, sleepingUntil: at(120)) == "Failover sleeping until \(localTime(at(120), now: start))")
        #expect(try summary(enabled: true, next: nil) == "At 2%, no backup ready")
        #expect(try summary(enabled: true, next: "cred_side_laptop") == "At 2%, try Side project")
        #expect(try summary(enabled: true, next: "cred_api_laptop") == "At 2%, try Company API (API)")
    }

    @Test func aPinSaysEverythingInWords() throws {
        let state = try Demo().state()
        let work = try #require(state.subscriptions.first { $0.name == "Work" })
        let lines = state.pinDescription(work, now: state.generatedAt).split(separator: "\n")
        #expect(lines.first == "Work, Claude")
        #expect(lines[1].hasPrefix("5-hour: 3% left, out in "))
        #expect(lines.last == "In use on Devbox")
    }

    @Test func aServerOutsideTheAppIsOnlyAProblemWithoutAnswers() throws {
        let address = try #require(URL(string: "http://127.0.0.1:7484"))
        #expect(!ServiceWords(.portTaken(by: "tally (process 20)"), address: address, isConnected: true).isProblem)
        #expect(ServiceWords(.portTaken(by: "node (process 20)"), address: address, isConnected: false).title == "Port 7484 is in use")
        #expect(ServiceWords(.needsApproval, address: address, isConnected: false).action == .openLoginItems)
        #expect(ServiceWords(.refused("Operation not permitted"), isOn: false, address: address, isConnected: false).title == "macOS did not let Tally stop its server")
    }

    @Test func timesOfDaySurviveThePicker() {
        for time in ["00:00", "02:30", "07:05", "23:59"] { #expect(TimeOfDay.text(TimeOfDay.date(time)) == time) }
    }
}

struct ActivityTests {
    private let now = try! Date("2026-12-25T03:00:00Z", strategy: .iso8601)

    private func entry(_ provider: Integration, _ model: String, _ cost: Double, unpriced: Int = 0) -> Activity.Entry {
        .init(provider: provider, model: model, requests: 2, tokens: .init(input: 100, output: 10, reasoning: 5, cacheRead: 1000, cacheWrite: 50),
              estimatedCost: cost, unpricedRequests: unpriced)
    }

    private func report(_ zone: String, _ days: (String, [Activity.Entry])...) -> Activity {
        Activity(machineId: zone, scannedAt: now, timezone: zone, pricesAt: nil, days: days.map { .init(date: $0.0, entries: $0.1) })
    }

    private var utc: Activity {
        report("UTC", ("2026-12-25", [entry(.anthropic, "opus", 1)]), ("2026-12-24", [entry(.anthropic, "opus", 2), entry(.openAI, "gpt", 9)]),
               ("2026-12-19", [entry(.anthropic, "haiku", 4)]), ("2026-12-18", [entry(.anthropic, "haiku", 8)]),
               ("2026-11-26", [entry(.xAI, "grok", 16)]), ("2026-11-25", [entry(.xAI, "grok", 32)]))
    }

    @Test func rangesIncludeExactlyTheirOwnDays() {
        #expect(ActivityRange.allCases.map { ActivitySummary([utc], range: $0, now: now).total.cost } == [1, 11, 16, 40])
    }

    @Test func eachMachineCountsDaysInItsOwnTimeZone() {
        // It is still the 24th in New York.
        let newYork = report("America/New_York", ("2026-12-24", [entry(.anthropic, "opus", 5)]))
        let summary = ActivitySummary([utc, newYork], range: .today, now: now)
        #expect(summary.total.cost == 6)
        #expect(summary.providers.count == 1)
        #expect(summary.models.map(\.title) == ["opus"])
        #expect(summary.models.first?.total.requests == 4)
    }

    @Test func tokensAreCountedOnce() { #expect(ActivitySummary([utc], range: .today, now: now).total.tokens == 1165) }

    @Test func providersAreOrderedByCostAndUnpricedRequestsAreKept() {
        let summary = ActivitySummary([report("UTC", ("2026-12-25", [entry(.xAI, "grok", 0, unpriced: 2), entry(.openAI, "gpt", 3)]))], range: .today, now: now)
        #expect(summary.providers.map(\.provider) == [.openAI, .xAI])
        #expect(summary.total.unpriced == 2)
        #expect(summary.providers.last?.total.costText == "Unpriced")
    }

    @Test func modelsAreOrderedByCostAcrossProviders() {
        let day = [entry(.anthropic, "opus", 9), entry(.anthropic, "haiku", 1), entry(.openAI, "gpt", 5), entry(.xAI, "grok", 0, unpriced: 2)]
        #expect(ActivitySummary([report("UTC", ("2026-12-25", day))], range: .today, now: now).models.map(\.title) == ["opus", "gpt", "haiku", "grok"])
    }

    @Test func theTrendHasThirtyDaysEndingToday() {
        let summary = ActivitySummary([utc], range: .month, now: now)
        #expect(summary.days.count == 30)
        #expect([summary.days[29], summary.days[28], summary.days[0]].map(\.total.cost) == [1, 11, 16])
        #expect(summary.label(daysAgo: 0) == summary.rows(by: .day).first?.title)
    }
}
