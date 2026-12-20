import Foundation
import Testing
import CSQLite
import AppKit
import SwiftUI
import ServiceManagement
@testable import TallyCore
@testable import TallyApp

func fixture(_ name: String) throws -> Data {
    try Data(contentsOf: Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures")!)
}

private func warmupQuotas(at now: Date, used: Double = 0, reset: Date? = nil) -> TallyCore.Group<Quotas> {
    var group = TallyCore.Group<Quotas>()
    group.succeed(Quotas(windows: [QuotaWindow(id: "rolling", label: "5-hour", cadence: "rolling", durationSeconds: 18_000,
                                           durationSource: "provider", usedPercent: used, resetAt: reset)]), at: now)
    return group
}

@Test func warmupSchedulingJitterResetAndUserActivity() throws {
    let now = Date(timeIntervalSince1970: 1_900_000_000)
    var value = WarmupStatus()
    var ready = value.prepare(quotas: warmupQuotas(at: now), now: now, jitter: { 600 })
    #expect(!ready)
    #expect(value.nextAt == nil)
    value.enabled = true
    let reset = now.addingTimeInterval(100)
    ready = value.prepare(quotas: warmupQuotas(at: now, used: 50, reset: reset), now: now, jitter: { 600 })
    #expect(!ready)
    #expect(value.nextAt == reset.addingTimeInterval(600))
    var restored = try Wire.decoder().decode(WarmupStatus.self, from: Wire.encoder().encode(value))
    ready = restored.prepare(quotas: warmupQuotas(at: now, used: 50, reset: reset), now: now, jitter: { 1200 })
    #expect(!ready)
    #expect(restored.nextAt == value.nextAt)
    let due = reset.addingTimeInterval(600)
    ready = restored.prepare(quotas: warmupQuotas(at: due.addingTimeInterval(-1), reset: reset), now: due, jitter: { 600 })
    #expect(!ready)
    ready = restored.prepare(quotas: warmupQuotas(at: due, reset: reset), now: due, jitter: { 600 })
    #expect(ready)
    let newReset = due.addingTimeInterval(18_000)
    ready = restored.prepare(quotas: warmupQuotas(at: due, used: 1, reset: newReset), now: due, jitter: { 600 })
    #expect(!ready)
    #expect(restored.nextAt == newReset.addingTimeInterval(600))
}

@Test func warmupBlocksStaleExhaustedUnknownAndMissedWindows() {
    let now = Date(timeIntervalSince1970: 1_900_000_000)
    var value = WarmupStatus(); value.enabled = true
    value.nextAt = now
    var stale = warmupQuotas(at: now); stale.stale = true
    var ready = value.prepare(quotas: stale, now: now, jitter: { 600 })
    #expect(!ready)
    ready = value.prepare(quotas: warmupQuotas(at: now.addingTimeInterval(-301)), now: now, jitter: { 600 })
    #expect(!ready)
    ready = value.prepare(quotas: warmupQuotas(at: now, used: 100, reset: now.addingTimeInterval(-1)), now: now, jitter: { 600 })
    #expect(!ready)
    var weekly = warmupQuotas(at: now)
    weekly.data?.windows.append(QuotaWindow(id: "weekly", label: "Weekly", cadence: "weekly", durationSeconds: 604_800, durationSource: "provider", usedPercent: 100, resetAt: now.addingTimeInterval(1000)))
    ready = value.prepare(quotas: weekly, now: now, jitter: { 600 })
    #expect(!ready)
    #expect(value.nextAt == now.addingTimeInterval(1600))
    var awaitingReading = weekly; awaitingReading.stale = true
    ready = value.prepare(quotas: awaitingReading, now: now, jitter: { 600 })
    #expect(!ready)
    #expect(value.nextAt == now.addingTimeInterval(1600))
    ready = value.prepare(quotas: warmupQuotas(at: now, used: 5), now: now, jitter: { 600 })
    #expect(!ready)
    var grok = warmupQuotas(at: now)
    grok.data?.windows[0].durationSeconds = 604_800
    ready = value.prepare(quotas: grok, now: now, jitter: { 600 })
    #expect(!ready)
    value.nextAt = now.addingTimeInterval(-18_000)
    ready = value.prepare(quotas: warmupQuotas(at: now), now: now, jitter: { 600 })
    #expect(!ready)
    #expect(value.nextAt == now.addingTimeInterval(600))
}

@Test func warmupClaimPersistsCrashPauseAndMinimumInterval() throws {
    let now = Date(timeIntervalSince1970: 1_900_000_000)
    var value = WarmupStatus(); value.enabled = true; value.nextAt = now
    let first = value.claim(at: now)
    #expect(WarmupStatus.prompts.contains(first))
    var restored = try Wire.decoder().decode(WarmupStatus.self, from: Wire.encoder().encode(value))
    #expect(restored.suspended)
    var ready = restored.prepare(quotas: warmupQuotas(at: now), now: now, jitter: { 600 })
    #expect(!ready)
    restored.suspended = false
    ready = restored.prepare(quotas: warmupQuotas(at: now), now: now, jitter: { 600 })
    #expect(!ready)
    #expect(restored.nextAt == now.addingTimeInterval(18_600))
    let later = now.addingTimeInterval(18_000)
    restored.nextAt = later
    ready = restored.prepare(quotas: warmupQuotas(at: later), now: later, jitter: { 600 })
    #expect(ready)
    let second = restored.claim(at: later)
    #expect(second != first)
}

@Test func warmupDailyStartTimeQuietHoursOverlapPreventionAndActiveOrDepletedResume() throws {
    let zone = try #require(TimeZone(identifier: "America/New_York"))
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = zone
    func local(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
        calendar.date(from: DateComponents(timeZone: zone, year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    // Parse/format validation.
    #expect(WarmupStatus.parseStartTime("04:00")?.hour == 4)
    #expect(WarmupStatus.parseStartTime("04:00")?.minute == 0)
    #expect(WarmupStatus.parseStartTime("23:59")?.hour == 23)
    #expect(WarmupStatus.parseStartTime("23:59")?.minute == 59)
    #expect(WarmupStatus.parseStartTime("24:00") == nil)
    #expect(WarmupStatus.parseStartTime("04:60") == nil)
    #expect(WarmupStatus.parseStartTime("4:00") == nil)
    #expect(WarmupStatus.parseStartTime("noon") == nil)
    #expect(WarmupStatus.parseStartTime(nil) == nil)
    #expect(WarmupStatus.formatStartTime(hour: 4, minute: 5) == "04:05")

    // Legacy WarmupStatus JSON without startTime decodes as nil ("Any time").
    let legacyJSON = #"{"enabled":true,"message":"Scheduled","model":"openai/cheap","revision":"r1","suspended":false}"#
    let legacy = try Wire.decoder().decode(WarmupStatus.self, from: Data(legacyJSON.utf8))
    #expect(legacy.startTime == nil)

    // 1. Quiet hours [00:00, 04:00): idle at 02:00 waits until 04:00 + jitter without re-rolling jitter, then fires.
    var value = WarmupStatus()
    value.enabled = true
    value.startTime = "04:00"
    let twoAM = local(2026, 6, 10, 2, 0)
    var ready = value.prepare(quotas: warmupQuotas(at: twoAM), now: twoAM, timezone: zone, jitter: { 600 })
    #expect(!ready)
    #expect(value.nextAt == local(2026, 6, 10, 4, 10))
    #expect(value.message == "Waiting for daily start time")
    // Subsequent ticks during quiet hours keep the chosen jittered time.
    let threeThirty = local(2026, 6, 10, 3, 30)
    ready = value.prepare(quotas: warmupQuotas(at: threeThirty), now: threeThirty, timezone: zone, jitter: { 900 })
    #expect(!ready)
    #expect(value.nextAt == local(2026, 6, 10, 4, 10))
    // Ready once 04:10 arrives with a post-schedule quota reading.
    let fourTen = local(2026, 6, 10, 4, 10)
    ready = value.prepare(quotas: warmupQuotas(at: fourTen.addingTimeInterval(-1)), now: fourTen, timezone: zone, jitter: { 600 })
    #expect(!ready)
    ready = value.prepare(quotas: warmupQuotas(at: fourTen), now: fourTen, timezone: zone, jitter: { 600 })
    #expect(ready)

    // 2. Active 5h window at 04:00 (started manually at 01:30, resets at 06:30): does not fire at 04:00, resumes at 06:30 + jitter.
    var activeAtFour = WarmupStatus()
    activeAtFour.enabled = true
    activeAtFour.startTime = "04:00"
    let fourAM = local(2026, 6, 10, 4, 0)
    let sixThirty = local(2026, 6, 10, 6, 30)
    ready = activeAtFour.prepare(quotas: warmupQuotas(at: fourAM, used: 25, reset: sixThirty), now: fourAM, timezone: zone, jitter: { 600 })
    #expect(!ready)
    #expect(activeAtFour.nextAt == local(2026, 6, 10, 6, 40))
    #expect(activeAtFour.message == "Scheduled after the current window")
    let sixForty = local(2026, 6, 10, 6, 40)
    ready = activeAtFour.prepare(quotas: warmupQuotas(at: sixForty, used: 0, reset: sixThirty), now: sixForty, timezone: zone, jitter: { 600 })
    #expect(ready)

    // 3. Fully depleted 5h window at 04:00 (100% used, resets at 06:30): waits for allowance and resumes at 06:30 + jitter.
    var depletedAtFour = WarmupStatus()
    depletedAtFour.enabled = true
    depletedAtFour.startTime = "04:00"
    ready = depletedAtFour.prepare(quotas: warmupQuotas(at: fourAM, used: 100, reset: sixThirty), now: fourAM, timezone: zone, jitter: { 600 })
    #expect(!ready)
    #expect(depletedAtFour.nextAt == local(2026, 6, 10, 6, 40))
    #expect(depletedAtFour.message == "Waiting for available allowance")
    // Weekly block resetting during quiet hours (02:00 next day) defers to 04:00 next day + jitter.
    var weeklyBlocked = warmupQuotas(at: fourAM, used: 0)
    weeklyBlocked.data?.windows.append(QuotaWindow(id: "weekly", label: "Weekly", cadence: "weekly", durationSeconds: 604_800, durationSource: "provider", usedPercent: 100, resetAt: local(2026, 6, 11, 2, 0)))
    ready = depletedAtFour.prepare(quotas: weeklyBlocked, now: fourAM, timezone: zone, jitter: { 600 })
    #expect(!ready)
    #expect(depletedAtFour.nextAt == local(2026, 6, 11, 4, 10))

    // 4. Late-night overlap prevention: for startTime 04:00, cutoff is 23:00 (5h before 04:00).
    // A window resetting at 23:30 defers to tomorrow 04:00 + jitter instead of overlapping 04:00.
    var lateReset = WarmupStatus()
    lateReset.enabled = true
    lateReset.startTime = "04:00"
    let tenPM = local(2026, 6, 10, 22, 0)
    ready = lateReset.prepare(quotas: warmupQuotas(at: tenPM, used: 10, reset: local(2026, 6, 10, 23, 30)), now: tenPM, timezone: zone, jitter: { 600 })
    #expect(!ready)
    #expect(lateReset.nextAt == local(2026, 6, 11, 4, 10))
    // An idle window at 22:55 whose +10m jitter crosses 23:00 also defers to tomorrow 04:00 + jitter.
    var jitterCrosses = WarmupStatus()
    jitterCrosses.enabled = true
    jitterCrosses.startTime = "04:00"
    let tenFiftyFive = local(2026, 6, 10, 22, 55)
    ready = jitterCrosses.prepare(quotas: warmupQuotas(at: tenFiftyFive), now: tenFiftyFive, timezone: zone, jitter: { 600 })
    #expect(!ready)
    #expect(jitterCrosses.nextAt == local(2026, 6, 11, 4, 10))
    // A scheduled time of 22:55 that wakes late at 23:02 does not fire past cutoff.
    jitterCrosses.nextAt = local(2026, 6, 10, 22, 55)
    let elevenOhTwo = local(2026, 6, 10, 23, 2)
    ready = jitterCrosses.prepare(quotas: warmupQuotas(at: elevenOhTwo), now: elevenOhTwo, timezone: zone, jitter: { 600 })
    #expect(!ready)
    #expect(jitterCrosses.nextAt == local(2026, 6, 11, 4, 10))

    // 5. Start time 06:00: cutoff is midnight (since 06:00 - 5h = 01:00 > 00:00).
    // 23:30 + 10m = 23:40 is allowed (ends 04:40 < 06:00), whereas 00:05 waits until 06:00.
    var sixAMStart = WarmupStatus()
    sixAMStart.enabled = true
    sixAMStart.startTime = "06:00"
    let elevenThirty = local(2026, 6, 10, 23, 30)
    ready = sixAMStart.prepare(quotas: warmupQuotas(at: elevenThirty), now: elevenThirty, timezone: zone, jitter: { 600 })
    #expect(!ready)
    #expect(sixAMStart.nextAt == local(2026, 6, 10, 23, 40))
    sixAMStart.nextAt = nil
    let twelveOhFive = local(2026, 6, 11, 0, 5)
    ready = sixAMStart.prepare(quotas: warmupQuotas(at: twelveOhFive), now: twelveOhFive, timezone: zone, jitter: { 600 })
    #expect(!ready)
    #expect(sixAMStart.nextAt == local(2026, 6, 11, 6, 10))

    // 6. DST spring-forward night (2026-03-08 in America/New_York): 04:00 EDT is only 3h after midnight,
    // so 5 real hours earlier is 22:00 EST on March 7; 22:15 EST defers to March 8 04:00 EDT + jitter.
    var dst = WarmupStatus()
    dst.enabled = true
    dst.startTime = "04:00"
    let springEve = local(2026, 3, 7, 22, 15)
    ready = dst.prepare(quotas: warmupQuotas(at: springEve), now: springEve, timezone: zone, jitter: { 600 })
    #expect(!ready)
    #expect(dst.nextAt == local(2026, 3, 8, 4, 10))

    // 7. Very late startTime (23:55, 5m window < 20m max jitter) reserves 180s poll headroom (schedules at 23:57:00).
    var veryLate = WarmupStatus()
    veryLate.enabled = true
    veryLate.startTime = "23:55"
    let noon = local(2026, 6, 10, 12, 0)
    ready = veryLate.prepare(quotas: warmupQuotas(at: noon), now: noon, timezone: zone, jitter: { 1200 })
    #expect(!ready)
    #expect(veryLate.nextAt == local(2026, 6, 10, 23, 57))
    // Cutoff headroom applies to regular windows too: 22:48 + 10m = 22:58 (> 22:57) defers to tomorrow 04:00.
    var nearCutoff = WarmupStatus()
    nearCutoff.enabled = true
    nearCutoff.startTime = "04:00"
    let tenFortyEight = local(2026, 6, 10, 22, 48)
    ready = nearCutoff.prepare(quotas: warmupQuotas(at: tenFortyEight), now: tenFortyEight, timezone: zone, jitter: { 600 })
    #expect(!ready)
    #expect(nearCutoff.nextAt == local(2026, 6, 11, 4, 10))
    // 23:59 with no post-schedule poll before midnight rolls forward to tomorrow without firing after midnight.
    var lastMinute = WarmupStatus()
    lastMinute.enabled = true
    lastMinute.startTime = "23:59"
    ready = lastMinute.prepare(quotas: warmupQuotas(at: noon), now: noon, timezone: zone, jitter: { 600 })
    #expect(!ready)
    #expect(lastMinute.nextAt == local(2026, 6, 10, 23, 59))
    let afterMidnight = local(2026, 6, 11, 0, 1)
    ready = lastMinute.prepare(quotas: warmupQuotas(at: afterMidnight), now: afterMidnight, timezone: zone, jitter: { 600 })
    #expect(!ready)
    #expect(lastMinute.nextAt == local(2026, 6, 11, 23, 59))

    // 8. Midnight DST transition (America/Havana on March 8, 2026: 00:00 -> 01:00):
    // March 8 21:00 CDT must defer to March 9 00:30 CDT + jitter because cutoff is March 8 19:30 CDT.
    let havana = try #require(TimeZone(identifier: "America/Havana"))
    var havanaCal = Calendar(identifier: .gregorian)
    havanaCal.timeZone = havana
    let mar8Evening = havanaCal.date(from: DateComponents(timeZone: havana, year: 2026, month: 3, day: 8, hour: 21, minute: 0))!
    let mar9ZeroForty = havanaCal.date(from: DateComponents(timeZone: havana, year: 2026, month: 3, day: 9, hour: 0, minute: 40))!
    var havanaStatus = WarmupStatus()
    havanaStatus.enabled = true
    havanaStatus.startTime = "00:30"
    ready = havanaStatus.prepare(quotas: warmupQuotas(at: mar8Evening), now: mar8Evening, timezone: havana, jitter: { 600 })
    #expect(!ready)
    #expect(havanaStatus.nextAt == mar9ZeroForty)

    // 9. Timezone change (America/Los_Angeles -> America/New_York) recomputes a pending 04:10 PT (07:10 ET) to 04:10 ET.
    let pacific = try #require(TimeZone(identifier: "America/Los_Angeles"))
    var pacificCal = Calendar(identifier: .gregorian)
    pacificCal.timeZone = pacific
    let twoAMPacific = pacificCal.date(from: DateComponents(timeZone: pacific, year: 2026, month: 6, day: 10, hour: 2, minute: 0))!
    var travel = WarmupStatus()
    travel.enabled = true
    travel.startTime = "04:00"
    ready = travel.prepare(quotas: warmupQuotas(at: twoAMPacific), now: twoAMPacific, timezone: pacific, jitter: { 600 })
    #expect(!ready)
    #expect(travel.nextAt == local(2026, 6, 10, 7, 10))
    let threeAMEastern = local(2026, 6, 10, 3, 0)
    ready = travel.prepare(quotas: warmupQuotas(at: threeAMEastern), now: threeAMEastern, timezone: zone, jitter: { 600 })
    #expect(!ready)
    #expect(travel.nextAt == local(2026, 6, 10, 4, 10))
}

@Test func warmupOwnerPersistsValidatesAndRespectsDailyStartTime() async throws {
    let zone = try #require(TimeZone(identifier: "America/New_York"))
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = zone
    func local(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
        calendar.date(from: DateComponents(timeZone: zone, year: year, month: month, day: day, hour: hour, minute: minute))!
    }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let storage = root.appendingPathComponent("accounts.json")
    final class ClockBox: @unchecked Sendable {
        private let lock = NSLock()
        private var current: Date
        private var sentCount = 0
        init(_ date: Date) { current = date }
        func now() -> Date { lock.withLock { current } }
        func set(_ date: Date) { lock.withLock { current = date } }
        func recordSend() { lock.withLock { sentCount += 1 } }
        func sends() -> Int { lock.withLock { sentCount } }
    }
    let box = ClockBox(local(2026, 6, 10, 2, 0))
    func makeOwner() -> TallyOwner {
        TallyOwner(clock: { box.now() }, storageURL: storage, warmupSend: { _ in box.recordSend() }, warmupJitter: { 60 }, inventory: {
            InventoryRead(databaseIdentity: "db", credentials: [StoredCredential(storedID: "acct", name: "Account", key: "synthetic")])
        }, timezone: { zone }, collect: { _ in GoObservation(windows: warmupQuotas(at: box.now()).data!.windows) })
    }
    let owner = makeOwner()
    await owner.tick(); await owner.waitForCollection()
    let id = try #require(await owner.snapshot().accounts.first?.id)
    await #expect(throws: Fault.self) { try await owner.setWarmup(accountID: id, enabled: true, model: "opencode-go/cheap", startTime: "25:00") }
    try await owner.setWarmup(accountID: id, enabled: true, model: "opencode-go/cheap", startTime: "04:00")
    // Immediately computes nextAt before tick() with zero sends.
    #expect(await owner.warmupReadings()[id]?.nextAt == local(2026, 6, 10, 4, 1))
    #expect(box.sends() == 0)
    // Legacy overload without startTime preserves the saved startTime.
    try await owner.setWarmup(accountID: id, enabled: true, model: "opencode-go/cheap")
    #expect(await owner.warmupReadings()[id]?.startTime == "04:00")
    await owner.tick()
    #expect(await owner.warmupReadings()[id]?.nextAt == local(2026, 6, 10, 4, 1))
    #expect(box.sends() == 0)
    await owner.shutdown()

    // Persists across restart and fires once 04:01 arrives with a fresh quota reading.
    let restarted = makeOwner()
    await restarted.tick(); await restarted.waitForCollection(); await restarted.tick()
    #expect(await restarted.warmupReadings()[id]?.startTime == "04:00")
    #expect(box.sends() == 0)
    box.set(local(2026, 6, 10, 4, 1))
    try await restarted.refresh(accountIDs: [id]); await restarted.waitForCollection()
    await restarted.tick(); await restarted.waitForWarmup()
    #expect(box.sends() == 1)
    box.set(local(2026, 6, 10, 4, 2))
    await restarted.tick(); await restarted.waitForCollection()
    #expect(await restarted.snapshot().accounts.first?.groups.quotas.observedAt == box.now())

    // Clearing startTime back to nil ("Any time") persists via setWarmupStartTime.
    try await restarted.setWarmupStartTime(accountID: id, startTime: nil)
    #expect(await restarted.warmupReadings()[id]?.startTime == nil)
    await restarted.shutdown()
}

@Test func warmupNowKeepsSettingsAndBlocksImmediateAutomaticResend() async throws {
    final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var current = Date(timeIntervalSince1970: 1_900_000_000)
        private var sent: [String] = []
        func now() -> Date { lock.withLock { current } }
        func advance(_ seconds: TimeInterval) { lock.withLock { current += seconds } }
        func record(_ model: String) { lock.withLock { sent.append(model) } }
        func sends() -> [String] { lock.withLock { sent } }
    }
    let box = Box()
    let owner = TallyOwner(clock: { box.now() }, warmupSend: { box.record($0.model) }, warmupJitter: { 60 }, inventory: {
        InventoryRead(databaseIdentity: "db", credentials: [StoredCredential(storedID: "acct", name: "Account", key: "synthetic")])
    }, collect: { _ in GoObservation(windows: warmupQuotas(at: box.now()).data!.windows) })
    await owner.tick(); await owner.waitForCollection()
    let id = try #require(await owner.snapshot().accounts.first?.id)
    try await owner.setWarmup(accountID: id, enabled: true, model: "opencode-go/cheap")
    let before = try #require(await owner.warmupStatuses()[id])
    await #expect(throws: Fault.self) { try await owner.warmUpNow(accountID: id, model: "openai/cheap") }
    try await owner.warmUpNow(accountID: id, model: "opencode-go/other")
    #expect(box.sends() == ["opencode-go/other"])
    let after = try #require(await owner.warmupStatuses()[id])
    #expect(after.enabled == before.enabled && after.model == before.model && after.startTime == before.startTime && after.suspended == before.suspended)
    #expect(after.lastAttemptAt == box.now())
    box.advance(60)
    await owner.tick(); await owner.waitForCollection()
    #expect(await owner.snapshot().accounts.first?.groups.quotas.observedAt == box.now())
    // The provider still reports an idle window, but the scheduler must not send a second message for it.
    for step in [3.0 * 3600, 120] {
        box.advance(step)
        try await owner.refresh(accountIDs: [id]); await owner.waitForCollection()
        await owner.tick(); await owner.waitForWarmup()
    }
    #expect(box.sends() == ["opencode-go/other"])
    await owner.shutdown()
}

@Test func warmupStartTimeEditPreservesPauseDisabledAndInFlightSend() async throws {
    let zone = try #require(TimeZone(identifier: "America/New_York"))
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = zone
    func local(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
        calendar.date(from: DateComponents(timeZone: zone, year: year, month: month, day: day, hour: hour, minute: minute))!
    }
    actor Gate {
        private var startedContinuation: CheckedContinuation<Void, Never>?
        private var releaseContinuation: CheckedContinuation<Void, Never>?
        private var hasStarted = false
        private var shouldFail = false
        var sends = 0

        func arm(fail: Bool) { shouldFail = fail; hasStarted = false }
        func enter() async throws {
            sends += 1
            hasStarted = true
            startedContinuation?.resume(); startedContinuation = nil
            await withCheckedContinuation { releaseContinuation = $0 }
            if shouldFail { throw Fault("warmup_failed", "Provider rejected request") }
        }
        func waitUntilStarted() async {
            if hasStarted { return }
            await withCheckedContinuation { startedContinuation = $0 }
        }
        func release() {
            releaseContinuation?.resume(); releaseContinuation = nil
        }
    }
    final class ClockBox: @unchecked Sendable {
        private let lock = NSLock()
        private var current: Date
        init(_ date: Date) { current = date }
        func now() -> Date { lock.withLock { current } }
        func set(_ date: Date) { lock.withLock { current = date } }
    }
    let gate = Gate()
    let clock = ClockBox(local(2026, 6, 10, 9, 0))
    let owner = TallyOwner(clock: { clock.now() }, warmupSend: { _ in try await gate.enter() }, warmupJitter: { 60 }, inventory: {
        InventoryRead(databaseIdentity: "db", credentials: [StoredCredential(storedID: "acct", name: "Account", key: "synthetic")])
    }, timezone: { zone }, collect: { _ in GoObservation(windows: warmupQuotas(at: clock.now()).data!.windows) })
    await owner.tick(); await owner.waitForCollection()
    let id = try #require(await owner.snapshot().accounts.first?.id)
    try await owner.setWarmup(accountID: id, enabled: true, model: "opencode-go/cheap", startTime: "04:00")
    await gate.arm(fail: true)
    clock.set(local(2026, 6, 10, 9, 1))
    try await owner.refresh(accountIDs: [id]); await owner.waitForCollection()
    await owner.tick()
    await gate.waitUntilStarted()
    // Editing startTime while a send is in flight must not cancel it or drop its completion.
    try await owner.setWarmupStartTime(accountID: id, startTime: "05:00")
    try await owner.setWarmup(accountID: id, enabled: true, model: "opencode-go/cheap", startTime: "05:30")
    await gate.release()
    await owner.waitForWarmup()
    let afterFailure = try #require(await owner.warmupStatuses()[id])
    #expect(afterFailure.suspended == true)
    #expect(afterFailure.message == "Provider rejected request")
    #expect(afterFailure.startTime == "05:30")
    // Editing startTime while suspended (including an idempotent retry with the same startTime) must not clear suspended or resume.
    try await owner.setWarmupStartTime(accountID: id, startTime: "06:00")
    try await owner.setWarmup(accountID: id, enabled: true, model: "opencode-go/cheap", startTime: "06:30")
    try await owner.setWarmup(accountID: id, enabled: true, model: "opencode-go/cheap", startTime: "06:30")
    let stillPaused = try #require(await owner.warmupStatuses()[id])
    #expect(stillPaused.suspended == true)
    #expect(stillPaused.message == "Provider rejected request")
    #expect(stillPaused.startTime == "06:30")
    #expect(await gate.sends == 1)
    // Explicit Resume (unchanged enabled/model, omitted startTime) clears suspended and preserves startTime.
    try await owner.setWarmup(accountID: id, enabled: true, model: "opencode-go/cheap")
    let resumed = try #require(await owner.warmupStatuses()[id])
    #expect(resumed.suspended == false)
    #expect(resumed.startTime == "06:30")
    // Turning off then calling setWarmupStartTime keeps it disabled.
    try await owner.setWarmup(accountID: id, enabled: false, model: "opencode-go/cheap")
    try await owner.setWarmupStartTime(accountID: id, startTime: "07:00")
    let disabled = try #require(await owner.warmupStatuses()[id])
    #expect(disabled.enabled == false)
    #expect(disabled.startTime == "07:00")
    await owner.shutdown()
}

@Test func warmupLateStart2355FiresUnder120sPollingWithMaxJitter() async throws {
    let zone = try #require(TimeZone(identifier: "America/New_York"))
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = zone
    func local(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, _ second: Int = 0) -> Date {
        calendar.date(from: DateComponents(timeZone: zone, year: year, month: month, day: day, hour: hour, minute: minute, second: second))!
    }
    final class StateBox: @unchecked Sendable {
        private let lock = NSLock()
        private var current: Date
        private var sent = 0
        init(_ date: Date) { current = date }
        func now() -> Date { lock.withLock { current } }
        func set(_ date: Date) { lock.withLock { current = date } }
        func recordSend() { lock.withLock { sent += 1 } }
        func sends() -> Int { lock.withLock { sent } }
    }
    let box = StateBox(local(2026, 6, 10, 23, 55, 10))
    let owner = TallyOwner(clock: { box.now() }, warmupSend: { _ in box.recordSend() }, warmupJitter: { 1200 }, inventory: {
        InventoryRead(databaseIdentity: "db", credentials: [StoredCredential(storedID: "acct", name: "Account", key: "synthetic")])
    }, timezone: { zone }, collect: { _ in GoObservation(windows: warmupQuotas(at: box.now()).data!.windows) })
    // Unfavorable poll phase: poll lands at 23:55:10, so next automatic 120s poll lands at 23:57:10 (after 23:57:00 nextAt, before midnight).
    await owner.tick(); await owner.waitForCollection()
    let id = try #require(await owner.snapshot().accounts.first?.id)
    try await owner.setWarmup(accountID: id, enabled: true, model: "opencode-go/cheap", startTime: "23:55")
    #expect(await owner.warmupReadings()[id]?.nextAt == local(2026, 6, 10, 23, 57, 0))
    box.set(local(2026, 6, 10, 23, 57, 10))
    await owner.tick(); await owner.waitForCollection(); await owner.tick(); await owner.waitForWarmup()
    #expect(box.sends() == 1)
    await owner.shutdown()
}

@Test func warmupTracksChangingWindowsWithoutPlanAssumptions() throws {
    let now = Date(timeIntervalSince1970: 1_900_000_000)
    var value = WarmupStatus(); value.enabled = true; value.model = "openai/cheap"
    for plan in ["plus", "pro", "self_serve_business_pro"] {
        var groups = AccountGroups()
        for payload in [
            "{\"plan_type\":\"\(plan)\",\"rate_limit\":{\"primary_window\":{\"limit_window_seconds\":18000,\"used_percent\":0}}}",
            "{\"plan_type\":\"\(plan)\",\"rate_limit\":{\"primary_window\":{\"limit_window_seconds\":604800,\"used_percent\":10}}}",
            "{\"plan_type\":\"\(plan)\",\"rate_limit\":null}"
        ] {
            for observation in try OpenAIUsage.decodeUsage(Data(payload.utf8), at: now) { observation.apply(to: &groups, at: now) }
            let ready = value.prepare(quotas: groups.quotas, now: now, jitter: { 600 })
            #expect(!ready)
            if payload.contains("18000") {
                #expect(value.nextAt == now.addingTimeInterval(600))
            } else {
                #expect(value.nextAt == nil && value.resetAt == nil)
                #expect(value.message == "Not needed: no applicable five-hour window")
                #expect(value.enabled)
            }
        }
    }
    var groups = AccountGroups()
    for observation in try OpenAIUsage.decodeUsage(Data(#"{"plan_type":"plus"}"#.utf8), at: now) { observation.apply(to: &groups, at: now) }
    var ready = value.prepare(quotas: groups.quotas, now: now, jitter: { 600 })
    #expect(!ready)
    #expect(value.message == "Waiting for quota information")
    ready = value.prepare(quotas: warmupQuotas(at: now), now: now, jitter: { 600 })
    #expect(!ready)
    #expect(value.nextAt == now.addingTimeInterval(600))
}

@Test func warmupUsesSelectedModelAndNeverWarmsFixedWindows() {
    let now = Date(timeIntervalSince1970: 1_900_000_000)
    var value = WarmupStatus(); value.enabled = true; value.model = "openai/cheap"
    var quotas = warmupQuotas(at: now)
    quotas.data?.windows[0].scope = "model"
    quotas.data?.windows[0].modelId = "other"
    var ready = value.prepare(quotas: quotas, now: now, jitter: { 600 })
    #expect(!ready)
    #expect(value.message == "Not needed: no applicable five-hour window")
    quotas.data?.windows[0].modelId = "cheap"
    ready = value.prepare(quotas: quotas, now: now, jitter: { 600 })
    #expect(!ready)
    #expect(value.nextAt == now.addingTimeInterval(600))
    quotas.data?.windows.append(QuotaWindow(id: "weekly", label: "Weekly", cadence: "weekly", durationSeconds: 604_800, durationSource: "provider", usedPercent: 100, resetAt: now.addingTimeInterval(1000)))
    ready = value.prepare(quotas: quotas, now: now, jitter: { 600 })
    #expect(!ready)
    #expect(value.message == "Waiting for available allowance")
    for cadence in ["weekly", "monthly"] {
        quotas.data?.windows = [QuotaWindow(id: cadence, label: cadence, cadence: cadence, durationSeconds: cadence == "weekly" ? 604_800 : nil, durationSource: "provider", usedPercent: 0)]
        #expect(WarmupStatus.availability(quotas: quotas, model: value.model, now: now) == .unnecessary)
        ready = value.prepare(quotas: quotas, now: now, jitter: { 600 })
        #expect(!ready)
        #expect(value.message == "Not needed: no applicable five-hour window")
        #expect(value.nextAt == nil)
    }
}

@Test func warmupCannotBeEnabledWithoutApplicableWindow() async throws {
    let now = Date()
    let owner = TallyOwner(clock: { now }, inventory: {
        InventoryRead(databaseIdentity: "test", credentials: [StoredCredential(storedID: "weekly", name: "Weekly only", key: "synthetic")])
    }, collect: { _ in
        GoObservation(windows: [QuotaWindow(id: "weekly", label: "Weekly", cadence: "weekly", durationSeconds: 604_800, durationSource: "provider", usedPercent: 0)])
    })
    await owner.tick(); await owner.waitForCollection()
    let id = try #require(await owner.snapshot().accounts.first?.id)
    await #expect(throws: Fault.self) { try await owner.setWarmup(accountID: id, enabled: true, model: "opencode-go/cheap") }
    #expect(await owner.warmupStatuses()[id]?.enabled != true)
    await owner.shutdown()
}

@Test func warmupModelPickerUsesProviderVisibility() throws {
    let data = Data(#"{"models":[{"slug":"cheap","display_name":"Cheap","visibility":"list"},{"slug":"old","display_name":"Old","visibility":"hide"}]}"#.utf8)
    #expect(try ProviderWarmup.decodeModels(data, provider: "openai").map(\.id) == ["openai/cheap"])
}

private final class WarmupScenario: @unchecked Sendable {
    private let lock = NSLock()
    private var time = Date(timeIntervalSince1970: 1_900_000_000)
    private var sent: [String] = []
    func now() -> Date { lock.withLock { time } }
    func advance() { lock.withLock { time += 120 } }
    func sends() -> [String] { lock.withLock { sent } }
    func send(_ request: WarmupRequest) throws {
        lock.withLock { sent.append(request.credential.storedID) }
        throw Fault("warmup_model_unavailable", "Choose another model")
    }
    func owner(storage: URL) -> TallyOwner {
        TallyOwner(clock: { self.now() }, storageURL: storage, warmupSend: { try self.send($0) }, warmupJitter: { 1 }, inventory: {
            InventoryRead(databaseIdentity: "db", credentials: [StoredCredential(storedID: "selected", name: "Selected", key: "synthetic"), StoredCredential(storedID: "other", name: "Other", key: "other")])
        }, collect: { _ in GoObservation(windows: warmupQuotas(at: self.now()).data!.windows) })
    }
}

@Test func warmupOwnerOptInFailurePauseAndRestart() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let storage = root.appendingPathComponent("accounts.json")
    let scenario = WarmupScenario()
    let owner = scenario.owner(storage: storage)
    await owner.tick(); await owner.waitForCollection(); await owner.tick()
    #expect(scenario.sends().isEmpty)
    let id = try #require(await owner.snapshot().accounts.first(where: { $0.name == "Selected" })?.id)
    await #expect(throws: Fault.self) { try await owner.setWarmup(accountID: id, enabled: true, model: "openai/other") }
    try await owner.setWarmup(accountID: id, enabled: true, model: "opencode-go/cheap")
    await owner.tick()
    scenario.advance()
    await owner.tick(); await owner.waitForCollection(); await owner.tick(); await owner.waitForWarmup()
    #expect(scenario.sends() == ["selected"])
    #expect(await owner.warmupStatuses()[id]?.message == "Choose another model")
    #expect(await owner.warmupStatuses()[id]?.lastAttemptAt == nil)
    await owner.shutdown()
    let restarted = scenario.owner(storage: storage)
    await restarted.tick(); await restarted.waitForCollection(); await restarted.tick()
    #expect(await restarted.warmupStatuses()[id]?.suspended == true)
    #expect(scenario.sends() == ["selected"])
    try await restarted.setWarmup(accountID: id, enabled: true, model: "opencode-go/cheap")
    #expect(await restarted.warmupStatuses()[id]?.suspended == false)
    #expect(await restarted.warmupReadings()[id]?.needsAttention == false)
    #expect(scenario.sends() == ["selected"])
    await restarted.shutdown()
}

private func warmupDatabase(_ url: URL, sql: String) throws {
    var db: OpaquePointer?
    #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
    defer { sqlite3_close(db) }
    #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
}

@Test func warmupModelLoadingReadsLatestTokenWithoutWritingDatabase() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("source.db")
    let schema = "CREATE TABLE credential (id TEXT, integration_id TEXT, label TEXT, value TEXT, active INTEGER, time_created INTEGER, time_updated INTEGER);"
    try warmupDatabase(source, sql: schema + "INSERT INTO credential VALUES ('selected', 'openai', 'Selected', '{\"type\":\"oauth\",\"methodID\":\"chatgpt-browser\",\"access\":\"synthetic\",\"refresh\":\"must-stay-in-source\",\"expires\":4102444800000}', 0, 1, 1); INSERT INTO credential VALUES ('other', 'opencode-go', 'Other', '{\"type\":\"key\",\"key\":\"other\"}', 1, 1, 1);")
    let owner = TallyOwner(clock: { Date() }, warmupModels: { credential in
        #expect(credential.key == "updated-by-opencode")
        return [WarmupModel(id: "openai/cheap", name: "Cheap")]
    }, inventory: { try OpenCodeInventory(path: source.path).read() }, collect: { _ in throw Fault("unused", "Unused") })
    try await owner.refresh(accountIDs: [])
    let id = try #require(await owner.snapshot().accounts.first(where: { $0.name == "Selected" })?.id)
    // Simulate OpenCode changing its token after Tally's inventory scan, including an expired token.
    try warmupDatabase(source, sql: "UPDATE credential SET value = json_set(value, '$.access', 'updated-by-opencode', '$.expires', 1000) WHERE id = 'selected'")
    let before = try Data(contentsOf: source)
    #expect(try await owner.warmupModels(accountID: id).map(\.id) == ["openai/cheap"])
    #expect(try Data(contentsOf: source) == before)
    #expect(await owner.warmupStatuses()[id] == nil)
    await owner.shutdown()
}

@Test func warmupDirectRequestsUseSelectedAccountAndConfirmCompletion() async throws {
    for provider in ["anthropic", "openai", "opencode-go", "xai"] {
        actor Counter {
            var calls = 0
            func record() { calls += 1 }
        }
        let counter = Counter()
        let runner = ProviderWarmup(transport: { request in
            await counter.record()
            #expect(request.httpMethod == "POST")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer selected")
            if provider == "openai" { #expect(request.value(forHTTPHeaderField: "ChatGPT-Account-Id") == "workspace") }
            let data = try #require(request.httpBody)
            let body = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(body["model"] as? String == "cheap")
            #expect(body["tools"] == nil)
            let response: String
            switch provider {
            case "anthropic":
                #expect(request.url?.absoluteString == "https://api.anthropic.com/v1/messages?beta=true")
                #expect(request.value(forHTTPHeaderField: "X-Claude-Code-Session-Id") != nil)
                #expect(body["stream"] as? Bool == true)
                let system = try #require(body["system"] as? [[String: String]])
                #expect(system.first?["text"] == "x-anthropic-billing-header: cc_version=2.1.257.1a0; cc_entrypoint=sdk-cli;")
                #expect(system.last?["text"] == "You are a Claude agent, built on Anthropic's Claude Agent SDK.")
                #expect(request.value(forHTTPHeaderField: "anthropic-beta")?.contains("oauth-2025-04-20") == true)
                response = "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\n\ndata: {\"type\":\"message_stop\"}\n\n"
            case "openai":
                #expect(request.url?.absoluteString == "https://chatgpt.com/backend-api/codex/responses")
                #expect(body["store"] as? Bool == false)
                #expect(request.value(forHTTPHeaderField: "session-id") == body["prompt_cache_key"] as? String)
                response = "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n"
            case "opencode-go":
                #expect(request.url?.absoluteString == "https://opencode.ai/zen/go/v1/chat/completions")
                #expect(request.value(forHTTPHeaderField: "x-opencode-session") != nil)
                response = #"{"choices":[{"finish_reason":"stop"}]}"#
            default:
                #expect(request.url?.path.hasSuffix("chat/completions") == true)
                response = #"{"choices":[{"finish_reason":"stop"}]}"#
            }
            return ResetHTTPResponse(status: 200, body: Data(response.utf8))
        })
        try await runner.send(WarmupRequest(credential: StoredCredential(storedID: "selected", name: "Selected", key: "selected", provider: provider, workspace: "workspace"), model: provider + "/cheap", prompt: "What is 9 times 7?"))
        #expect(await counter.calls == 1)
    }
    #expect(throws: Fault.self) { try ProviderWarmup.confirm(Data("data: {\"type\":\"response.created\"}\n".utf8), provider: "openai") }
    #expect(throws: Fault.self) { try ProviderWarmup.confirm(Data("data: {\"type\":\"message_stop\"}\n".utf8), provider: "anthropic") }
    #expect(throws: Fault.self) { try ProviderWarmup.confirm(Data("data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\n\ndata: {\"type\":\"message_stop\"}\n\ndata: {\"type\":\"error\"}\n".utf8), provider: "anthropic") }
}

@Test func warmupRegionRestrictionIsActionableAndDoesNotFallBack() async throws {
    actor Counter {
        var posts = 0
        func record() { posts += 1 }
    }
    let counter = Counter()
    let runner = ProviderWarmup(transport: { request in
        #expect(request.httpMethod == "POST")
        await counter.record()
        return ResetHTTPResponse(status: 403, body: Data(#"{"error":{"type":"RegionError","message":"Requires opt-in"}}"#.utf8))
    })
    do {
        try await runner.send(WarmupRequest(credential: StoredCredential(storedID: "test", name: "Test", key: "synthetic"), model: "opencode-go/selected", prompt: "Test"))
        Issue.record("Expected a regional hosting error")
    } catch let fault as Fault {
        #expect(fault.code == "warmup_model_region")
    }
    #expect(await counter.posts == 1)
}

@Test(arguments: ["glm-5.3-flash", "gpt-5.6-luna"]) func warmupGoUsesModelProtocolBeforeSending(model: String) async throws {
    actor Counter {
        var calls = 0
        func record() { calls += 1 }
    }
    let counter = Counter()
    let runner = ProviderWarmup(transport: { request in
        await counter.record()
        #expect(request.value(forHTTPHeaderField: "x-opencode-session") != nil)
        let data = try #require(request.httpBody)
        let body = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(body["model"] as? String == model)
        if model == "glm-5.3-flash" {
            #expect(request.url?.path == "/zen/go/v1/chat/completions")
            #expect(body["messages"] != nil && body["input"] == nil)
            return ResetHTTPResponse(status: 200, body: Data(#"{"choices":[{"finish_reason":"stop"}]}"#.utf8))
        }
        #expect(request.url?.path == "/zen/go/v1/responses")
        #expect(body["input"] != nil && body["messages"] == nil)
        return ResetHTTPResponse(status: 200, body: Data("data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n".utf8))
    })
    try await runner.send(WarmupRequest(credential: StoredCredential(storedID: "test", name: "Test", key: "synthetic"), model: "opencode-go/" + model, prompt: "What is 9 times 7?"))
    #expect(await counter.calls == 1)
}

@Test(arguments: [401, 500]) func warmupFailedMessageNeverRefreshesOrRetries(status: Int) async throws {
    actor Counter {
        var calls = 0
        func record() { calls += 1 }
    }
    let counter = Counter()
    let runner = ProviderWarmup(transport: { request in
        await counter.record()
        #expect(request.url?.absoluteString == "https://chatgpt.com/backend-api/codex/responses")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer expired")
        return ResetHTTPResponse(status: status, body: Data())
    })
    await #expect(throws: Fault.self) {
        try await runner.send(WarmupRequest(credential: StoredCredential(storedID: "test", name: "Test", key: "expired", provider: "openai", refresh: "never-use", expiresAt: .distantPast), model: "openai/cheap", prompt: "Test"))
    }
    #expect(await counter.calls == 1)
}

@Test func warmupLiveModelDiscovery() async throws {
    guard let path = ProcessInfo.processInfo.environment["TALLY_WARMUP_LIVE_MODELS"] else { return }
    let inventory = try OpenCodeInventory(path: path).read()
    for provider in providerOrder {
        guard let credential = inventory.credentials.first(where: { $0.provider == provider && ($0.expiresAt.map { $0 > Date() } ?? true) }) else { continue }
        let models = try await ProviderWarmup().models(credential)
        #expect(!models.isEmpty, "\(provider) model discovery")
        print("\(provider): \(models.count) models")
    }
}

@Test func warmupAuthorizedLiveMessages() async throws {
    guard let path = ProcessInfo.processInfo.environment["TALLY_WARMUP_LIVE_SEND"] else { return }
    let inventory = try OpenCodeInventory(path: path).read()
    let targets = [("anthropic", "Personal", "claude-haiku-4-5-20251001"), ("openai", "Work", "gpt-5.6-luna"), ("opencode-go", "Extra", "glm-5.3-flash"), ("xai", "xAI", "grok-4.3")]
    for (provider, name, model) in targets {
        if let only = ProcessInfo.processInfo.environment["TALLY_WARMUP_LIVE_PROVIDER"], provider != only { continue }
        let matches = inventory.credentials.filter { $0.provider == provider && $0.name == name }
        #expect(matches.count == 1)
        let credential = try #require(matches.first)
        try #require(credential.expiresAt.map { $0.timeIntervalSinceNow > 120 } ?? true)
        let runner = ProviderWarmup(transport: { request in
            let response = try await SingleSendHTTP.send(request)
            if request.httpMethod == "POST" {
                print("\(provider)/\(name): HTTP \(response.status), \(response.body.count) response bytes")
                if response.status != 200 {
                    let text = String(decoding: response.body, as: UTF8.self).replacingOccurrences(of: credential.key, with: "[redacted]")
                    print(String(text.prefix(1000)))
                }
            }
            return response
        })
        try await runner.send(WarmupRequest(credential: credential, model: provider + "/" + model, prompt: "What is 9 times 7? Answer in one short sentence."))
        print("\(provider)/\(name): provider confirmed completion with \(model)")
    }
}

@Test @MainActor func loginApprovalStatusRefreshPreservesRegistrationErrors() {
    let runtime = Runtime(owner: ResetScenario().owner())
    runtime.readLoginStatus(.requiresApproval)
    #expect(runtime.loginEnabled)
    #expect(runtime.loginMessage != nil)
    runtime.readLoginStatus(.enabled)
    #expect(runtime.loginEnabled)
    #expect(runtime.loginMessage == nil)
    runtime.readLoginStatus(.requiresApproval)
    runtime.readLoginStatus(.notRegistered)
    #expect(!runtime.loginEnabled)
    #expect(runtime.loginMessage == nil)
    let error = "Launch at login could not be changed: synthetic failure"
    runtime.loginMessage = error
    for status in [SMAppService.Status.requiresApproval, .enabled, .notRegistered, .notFound] {
        runtime.readLoginStatus(status)
        #expect(runtime.loginMessage == error)
    }
}

private final class MemoryDomains: PersistentDomains {
    var domains: [String: [String: Any]] = [:]
    func persistentDomain(forName domainName: String) -> [String: Any]? { domains[domainName] }
    func setPersistentDomain(_ domain: [String: Any], forName domainName: String) { domains[domainName] = domain }
    func removePersistentDomain(forName domainName: String) { domains[domainName] = nil }
}

@Test func legacyPreferencesMoveOnceAndRepeatFirstLaunchLoginSetup() {
    let store = MemoryDomains()
    store.domains[BundleIdentifier.legacy] = ["port": 7600, "databasePath": "/tmp/opencode.db", "loginSetupCompleted": true]
    BundleIdentifier.migratePreferences(store)
    #expect(store.domains[BundleIdentifier.legacy] == nil)
    let current = store.domains[BundleIdentifier.current]
    #expect(current?["port"] as? Int == 7600)
    #expect(current?["databasePath"] as? String == "/tmp/opencode.db")
    #expect(current?["loginSetupCompleted"] == nil)

    store.domains[BundleIdentifier.current] = ["port": 7700]
    store.domains[BundleIdentifier.legacy] = ["port": 7600]
    BundleIdentifier.migratePreferences(store)
    #expect(store.domains[BundleIdentifier.current]?["port"] as? Int == 7700)
    #expect(store.domains[BundleIdentifier.legacy]?["port"] as? Int == 7600)

    let fresh = MemoryDomains()
    BundleIdentifier.migratePreferences(fresh)
    #expect(fresh.domains.isEmpty)
}

@Test func legacyKeychainItemsMoveOnFirstReadAndStayPutWhenSavingFails() {
    var legacy = [ServeSecrets.password: "old-password", ServeSecrets.token: "old-token"]
    var current: [String: String] = [:]
    var failWrites = true
    let secrets = ServeSecrets.migrating(
        from: ServeSecrets(read: { legacy[$0] ?? "" }, write: { legacy[$0] = $1.isEmpty ? nil : $1 }),
        to: ServeSecrets(read: { current[$0] ?? "" }, write: { name, value in
            if failWrites { throw Fault("keychain_unavailable", "synthetic failure") }
            current[name] = value.isEmpty ? nil : value
        }))
    #expect(secrets.read(ServeSecrets.password) == "old-password")
    #expect(legacy[ServeSecrets.password] == "old-password")
    #expect(current.isEmpty)

    failWrites = false
    #expect(secrets.read(ServeSecrets.password) == "old-password")
    #expect(current[ServeSecrets.password] == "old-password")
    #expect(legacy[ServeSecrets.password] == nil)
    #expect(legacy[ServeSecrets.token] == "old-token")

    try? secrets.write(ServeSecrets.password, "")
    #expect(secrets.read(ServeSecrets.password) == "")
    #expect(current[ServeSecrets.password] == nil)

    current[ServeSecrets.token] = "new-token"
    #expect(secrets.read(ServeSecrets.token) == "new-token")
    #expect(legacy[ServeSecrets.token] == "old-token")
}

private final class DisplayClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time = Date(timeIntervalSince1970: 1_900_000_000)
    func now() -> Date { lock.withLock { time } }
    func advance(_ seconds: TimeInterval) { lock.withLock { time += seconds } }
}

@Test @MainActor func displayLoopPublishesOnlyChangesAndTheMinuteRefresh() async throws {
    let clock = DisplayClock()
    // Halfway through a window with usage, so pacing is projected and moves with every clock read.
    let window = QuotaWindow(id: "five-hour", label: "5h", cadence: "rolling", durationSeconds: 18000, durationSource: "provider",
                             usedPercent: 40, resetAt: clock.now().addingTimeInterval(9000))
    let owner = TallyOwner(clock: { clock.now() }, inventory: {
        InventoryRead(databaseIdentity: "display", credentials: [StoredCredential(storedID: "display", name: "Display", key: "synthetic")])
    }, collect: { _ in GoObservation(windows: [window]) })
    try await owner.refresh(); await owner.waitForCollection()
    let runtime = Runtime(owner: owner)
    var published = 0
    let subscription = runtime.objectWillChange.sink { _ in published += 1 }
    defer { subscription.cancel() }
    await runtime.refreshDisplay(force: false)
    #expect(published == 2)
    #expect(runtime.snapshot?.accounts.first?.groups.quotas.data?.windows.first?.pacing != nil)
    for _ in 0..<5 {
        clock.advance(1)
        await runtime.refreshDisplay(force: false)
    }
    #expect(published == 2)
    await runtime.refreshDisplay(force: true)
    #expect(published == 4)
    // Aging past the staleness threshold changes the shared status inside both responses.
    clock.advance(300)
    await runtime.refreshDisplay(force: false)
    #expect(published == 6)
    #expect(runtime.snapshot?.accounts.first?.groups.quotas.stale == true)
    #expect(runtime.activity?.status.inventory.stale == true)
    await owner.shutdown()
}

@Test @MainActor func nativePresentationReference() throws {
    // Opt-in image evidence uses the real native views without starting the runtime or collection.
    guard let output = ProcessInfo.processInfo.environment["TALLY_PRESENTATION_OUTPUT"] else { return }
    _ = NSApplication.shared
    let runtime = Runtime(owner: ResetScenario().owner())
    let updater = Updater(startingUpdater: false)
    var snapshot = try Wire.decoder().decode(AccountsResponse.self, from: fixture("accounts"))
    let base = snapshot.accounts[0]
    let now = Date()
    snapshot.accounts = try (0..<14).map { index in
        var account = base
        account.id = "native-\(index)"; account.name = index == 0 ? "Personal with a deliberately long Account name" : "Account \(index + 1)"
        account.provider = ["anthropic", "openai", "opencode-go", "xai"][index % 4]
        account.identityColorIndex = index % 6; account.pinOrder = index
        account.groups = AccountGroups()
        let observations: [GroupObservation]
        switch account.provider {
        case "anthropic": observations = try AnthropicUsage.decode(fixture("anthropic-usage"))
        case "openai": observations = try OpenAIUsage.decodeUsage(fixture("openai-usage"), at: now)
        case "xai": observations = try GrokUsage.decode(fixture("grok-billing"))
        default:
            let go = try GoUsage.decode(fixture("go-valid"))
            observations = [.plan(Plan(name: "Go")), .quotas(Quotas(windows: go.windows))]
        }
        for observation in observations { observation.apply(to: &account.groups, at: now.addingTimeInterval(-90)) }
        if account.provider == "openai" {
            GroupObservation.resetDetails(try OpenAIUsage.decodeCredits(fixture("openai-credits"))).apply(to: &account.groups, at: now.addingTimeInterval(-90))
            account.groups.selectResetSummary()
        }
        if var quotas = account.groups.quotas.data {
            for i in quotas.windows.indices {
                quotas.windows[i].resetAt = now.addingTimeInterval(i == 0 ? 7200 : 259200)
                quotas.windows[i].derive(at: now, groupStale: index == 2)
            }
            account.groups.quotas.data = quotas
        }
        account.derivePresentation()
        return account
    }
    runtime.snapshot = snapshot
    runtime.activity = try Wire.decoder().decode(ActivityResponse.self, from: fixture("activity"))
    runtime.activity?.activity.stale = true
    runtime.activityRange = .last30days
    try FileManager.default.createDirectory(atPath: output, withIntermediateDirectories: true)
    try Wire.encoder().encode(snapshot).write(to: URL(fileURLWithPath: output).appendingPathComponent("accounts.json"))
    func capture<V: View>(_ view: V, width: CGFloat, height: CGFloat, name: String, dark: Bool) throws {
        let host = NSHostingView(rootView: view.background(dark ? Color(red: 0.11, green: 0.11, blue: 0.12) : Color(red: 0.96, green: 0.96, blue: 0.97)).environment(\.colorScheme, dark ? .dark : .light))
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        host.frame = NSRect(x: 0, y: 0, width: width, height: height)
        host.layoutSubtreeIfNeeded()
        let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        try #require(image.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: output).appendingPathComponent(name + ".png"))
        if name.contains("pins") { #expect(host.fittingSize.width <= width) }
    }
    for dark in [false, true] {
        let suffix = dark ? "dark" : "light"
        try capture(Dashboard(runtime: runtime, updater: updater, showSettings: {}, dismiss: {}), width: 360, height: 650, name: "native-360-\(suffix)", dark: dark)
        try capture(TallySettings(runtime: runtime, updater: updater), width: 520, height: 560, name: "settings-\(suffix)", dark: dark)
        var paced = QuotaWindow(id: "weekly", label: "Weekly", cadence: "weekly", durationSeconds: 604_800, durationSource: "provider", usedPercent: 31, resetAt: now.addingTimeInterval(449_280))
        paced.derive(at: now, groupStale: false)
        var healthy = paced
        healthy.usedPercent = 10; healthy.derive(at: now, groupStale: false)
        try capture(VStack(spacing: 20) {
            QuotaRow(window: healthy, now: now)
            QuotaRow(window: paced, now: now)
        }.padding(12), width: 336, height: 180, name: "quota-pacing-\(suffix)", dark: dark)
        try capture(RecordedActivity(runtime: runtime).padding(12), width: 360, height: 640, name: "native-activity-\(suffix)", dark: dark)
        let previousActivity = runtime.activity
        runtime.activity?.activity.data = try Wire.decoder().decode(ActivityData.self, from: fixture("activity-pricing"))
        runtime.activityRange = .today
        try capture(RecordedActivity(runtime: runtime).padding(12), width: 360, height: 1100, name: "native-pricing-\(suffix)", dark: dark)
        runtime.activity = previousActivity
        runtime.activityRange = .last30days
        for account in snapshot.accounts.prefix(4) {
            try capture(AccountCard(account: account, runtime: runtime), width: 336, height: 460, name: "native-\(account.provider)-\(suffix)", dark: dark)
        }
        var limited = snapshot.accounts[0]
        limited.name = "Work"; limited.active = false
        let weeklyIndex = try #require(limited.groups.quotas.data?.windows.firstIndex { $0.scope == "account" && $0.cadence == "weekly" })
        limited.groups.quotas.data?.windows[weeklyIndex].usedPercent = 100
        limited.groups.quotas.data?.windows[weeklyIndex].derive(at: now, groupStale: false)
        try capture(AccountCard(account: limited, runtime: runtime), width: 336, height: 172, name: "native-weekly-limit-\(suffix)", dark: dark)
        try capture(HStack(spacing: 14) { Spacer(); MenuPins(runtime: runtime); Text("Mon Sep 7 16:00").font(.system(size: 12)) }.padding(.horizontal, 12), width: 1440, height: 24, name: "native-14-pins-\(suffix)", dark: dark)
        try capture(AccountDetails(account: snapshot.accounts[0]).padding(12), width: 336, height: 1800, name: "native-details-\(suffix)", dark: dark)
        let resetAccount = snapshot.accounts[1]
        let credit = try #require(resetAccount.groups.resetDetails.data?.credits.first)
        try capture(OpenAICreditDetails(account: resetAccount, runtime: runtime).padding(12), width: 336, height: 600, name: "native-reset-list-\(suffix)", dark: dark)
        try capture(OpenAICreditDetails(account: resetAccount, runtime: runtime, confirming: credit.id).padding(12), width: 336, height: 700, name: "native-reset-confirm-\(suffix)", dark: dark)
        var operation = try Wire.decoder().decode([Redemption].self, from: fixture("redemptions"))[1]
        operation.accountId = resetAccount.id; operation.accountName = resetAccount.name
        runtime.resetOperations[resetAccount.id] = operation
        var unavailable = resetAccount
        unavailable.groups.resetDetails.data = nil; unavailable.groups.resetSummary.data = nil
        try capture(AccountCard(account: unavailable, runtime: runtime, resetExplanation: true).padding(12), width: 360, height: 650, name: "native-reset-unknown-\(suffix)", dark: dark)
        runtime.resetOperations = [:]
    }
    for index in snapshot.accounts.indices { snapshot.accounts[index].pinned = false; snapshot.accounts[index].pinOrder = nil }
    runtime.snapshot = snapshot
    try capture(Dashboard(runtime: runtime, updater: updater, showSettings: {}, dismiss: {}), width: 360, height: 650, name: "native-unpinned", dark: false)
    let fallback = NSHostingView(rootView: MenuPins(runtime: runtime))
    #expect(fallback.fittingSize.width < 50)
    snapshot.accounts = []
    runtime.snapshot = snapshot
    try capture(Dashboard(runtime: runtime, updater: updater, showSettings: {}, dismiss: {}), width: 360, height: 650, name: "native-empty", dark: true)
}

@Test @MainActor func nativeQuotaWarningInteraction() async throws {
    guard let output = ProcessInfo.processInfo.environment["TALLY_PRESENTATION_OUTPUT"] else { return }
    _ = NSApplication.shared
    var account = Account(id: "warning-interaction", name: "Synthetic offline account")
    let now = Date()
    account.groups.quotas.succeed(Quotas(windows: []), at: now.addingTimeInterval(-600))
    account.groups.quotas.fail(Fault.connection(URLError(.notConnectedToInternet), provider: "Anthropic"), at: now)
    account.groups.quotas.nextAttemptAt = now.addingTimeInterval(480)
    let host = NSHostingView(rootView: QuotaWarning(account: account).padding(30))
    let window = NSWindow(contentRect: NSRect(x: 300, y: 300, width: 240, height: 120),
                          styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    window.makeKeyAndOrderFront(nil)
    defer { window.close() }
    try await Task.sleep(for: .milliseconds(200))
    let existingWindows = Set(NSApplication.shared.windows.map(\.windowNumber))
    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
        let event = try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: host.bounds.midX, y: host.bounds.midY),
                                                  modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        window.sendEvent(event)
    }
    try await Task.sleep(for: .milliseconds(300))
    let explanation = try #require(NSApplication.shared.windows.first { candidate in
        !existingWindows.contains(candidate.windowNumber) && candidate.isVisible
    })
    defer { explanation.close() }
    let view = try #require(explanation.contentView)
    let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
    view.cacheDisplay(in: view.bounds, to: image)
    try FileManager.default.createDirectory(atPath: output, withIntermediateDirectories: true)
    try #require(image.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: output).appendingPathComponent("native-quota-warning.png"))
}

@Test func cardsAndPinsSelectDistinctDurationsWithoutHidingUnknowns() async throws {
    let now = Date()
    func window(_ id: String, duration: Double?, used: Double?, scope: String = "account", cadence: String = "rolling") -> QuotaWindow {
        var result = QuotaWindow(id: id, label: id, scope: scope, cadence: cadence, durationSeconds: duration, durationSource: "provider", usedPercent: used, resetAt: now.addingTimeInterval(1800))
        result.derive(at: now, groupStale: false)
        return result
    }
    var account = Account(id: "fixture", name: "Fixture")
    account.groups.quotas.fail(Fault("provider_unavailable", "Synthetic network failure."), at: now)
    account.derivePresentation()
    #expect(account.pin.warning)
    #expect(account.pin.lines.isEmpty)
    let windows = [window("week", duration: 604800, used: 12), window("b", duration: 18000, used: 80),
                   window("a", duration: 18000, used: 80), window("fable", duration: 600, used: 99, scope: "model"),
                   window("month", duration: 1000, used: 99, cadence: "monthly"), window("unknown", duration: nil, used: 25)]
    account.groups.quotas.succeed(Quotas(windows: windows), at: now)
    account.derivePresentation()
    #expect(account.pin.lines.map(\.windowId) == ["a", "week"])
    #expect(account.pin.lines.map(\.remainingPercent) == [20, 88])
    #expect(account.overviewWindows.last?.id == "unknown")
    #expect(account.overviewWindows.filter { $0.durationSeconds == 18000 }.map(\.id) == ["a", "b"])
    account.groups.quotas.data?.windows.append(window("missing", duration: 18000, used: nil))
    account.derivePresentation()
    #expect(account.pin.lines.first?.windowId == "missing")
    #expect(account.pin.lines.first?.remainingPercent == nil)
    account.groups.quotas.data?.windows[0].stale = true
    account.derivePresentation()
    #expect(account.pin.warning)
    #expect(account.pin.lines.last?.remainingPercent == 88)
    account.groups.quotas.succeed(Quotas(windows: [windows[4], windows[5]]), at: now)
    account.derivePresentation()
    #expect(account.pin.lines.isEmpty)
    #expect(account.overviewWindows.last?.remainingPercent == 75)
    account.groups.quotas.observedAt = nil
    account.derivePresentation()
    #expect(account.pin.lines.isEmpty)
    let owner = TallyOwner(clock: { now }, inventory: {
        InventoryRead(databaseIdentity: "pin-fixture", credentials: [StoredCredential(storedID: "pin", name: "Pin", key: "synthetic")])
    }, collect: { _ in GoObservation(windows: windows) })
    try await owner.refresh(); await owner.waitForCollection()
    let shared = try #require(await owner.snapshot().accounts.first)
    #expect(shared.pin.lines.map(\.windowId) == ["a", "week"])
    #expect(shared.overviewWindows.last?.id == "unknown")
    await owner.shutdown()
}

@Test func grokCompatibleOmissionActualPeriodAndCreditUnits() throws {
    var groups = AccountGroups()
    for observation in try GrokUsage.decode(fixture("grok-billing")) { observation.apply(to: &groups, at: Date()) }
    let window = try #require(groups.quotas.data?.windows.first)
    #expect(window.usedPercent == 0)
    #expect(window.durationSeconds == 604800)
    #expect(window.durationSource == "provider")
    #expect(window.resetAt == (try Date("2030-09-12T13:45:37.894507Z", strategy: .iso8601)))
    let expected = try Wire.decoder().decode(ExtraUsage.self, from: fixture("grok-extra"))
    #expect(try Wire.encoder().encode(groups.extraUsage.data) == Wire.encoder().encode(expected))
    #expect(try GrokUsage.decodePlan(Data(#"{"default_model":"grok-4.6"}"#.utf8)) == nil)
    #expect(try GrokUsage.decodePlan(Data(#"{"subscription_tier_display":" SuperGrok "}"#.utf8))?.name == "SuperGrok")
    #expect(throws: Fault.self) { try GrokUsage.decodePlan(Data(#"{"subscription_tier_display":42}"#.utf8)) }
}

@Test func grokRejectsMalformedPresentPercentAndKeepsUnknownPAYG() throws {
    let source = try String(decoding: fixture("grok-billing"), as: UTF8.self)
    for value in ["null", "true", #""12""#, #""bad""#, "{}"] {
        let json = source.replacingOccurrences(of: "\"config\": {", with: "\"config\": {\"creditUsagePercent\":\(value),")
        #expect(throws: Fault.self) { try GrokUsage.decode(Data(json.utf8)) }
    }
    for json in ["{}", #"{"config":{}}"#, source.replacingOccurrences(of: "2030-09-12", with: "2030-09-01")] {
        #expect(throws: Fault.self) { try GrokUsage.decode(Data(json.utf8)) }
    }
    func read(_ json: String) throws -> AccountGroups {
        var groups = AccountGroups()
        for observation in try GrokUsage.decode(Data(json.utf8)) { observation.apply(to: &groups, at: Date()) }
        return groups
    }
    #expect(try read(source.replacingOccurrences(of: "TYPE_WEEKLY", with: "TYPE_MONTHLY")).quotas.data?.windows.isEmpty == true)
    #expect(try read(source.replacingOccurrences(of: "2030-09-05", with: "2030-09-06")).quotas.data?.windows.first?.durationSeconds == 518400)
    #expect(try read(source.replacingOccurrences(of: "2500", with: "0")).extraUsage.data?.presentation == "off")
    #expect(try read(source.replacingOccurrences(of: "{\"val\":2500}", with: "{}")).extraUsage.data?.enabled == nil)
    #expect(try read(source.replacingOccurrences(of: "{\"val\":125.5}", with: "{}")).extraUsage.data?.presentation == "unavailable")
    #expect(try read(source.replacingOccurrences(of: "125.5", with: "0")).extraUsage.data?.remainingPercent == 100)
    #expect(try read(source.replacingOccurrences(of: "125.5", with: "3000")).extraUsage.data?.remainingPercent == 0)
    #expect(throws: Fault.self) { try read(source.replacingOccurrences(of: "125.5", with: "-1")) }
    var extra = try Wire.decoder().decode(ExtraUsage.self, from: fixture("grok-extra"))
    extra.limit = nil; extra.derive()
    #expect(extra.presentation == "used_only" && extra.remaining == nil)
    extra.limit = Money(amount: "2500", currency: "USD", source: Money.Source(amount: "2500", unit: "USD")); extra.derive()
    #expect(extra.presentation == "used_only")
}

private final class GrokProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        #expect(request.httpMethod == "GET" && request.httpBody == nil)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer stored-grok")
        #expect(request.value(forHTTPHeaderField: "X-XAI-Token-Auth") == "xai-grok-cli")
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/json")
        #expect([GrokUsage.endpoint, GrokUsage.settingsEndpoint].contains(request.url))
        let settings = request.url == GrokUsage.settingsEndpoint
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: settings ? 401 : 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: settings ? Data("private upstream error".utf8) : (try! fixture("grok-billing")))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Test func grokOptionalSettingsFailurePreservesBillingAndPin() async throws {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [GrokProtocol.self]
    let client = GrokUsage(session: URLSession(configuration: configuration))
    let owner = TallyOwner(clock: { try! Date("2030-09-07T00:00:00Z", strategy: .iso8601) }, inventory: {
        InventoryRead(databaseIdentity: "grok-db", credentials: [StoredCredential(storedID: "grok", name: "Grok", key: "stored-grok", provider: "xai")])
    }, collections: { client.jobs(access: $0.key) }, collect: { _ in throw Fault("unexpected", "No Go request expected") })
    try await owner.refresh(); await owner.waitForCollection()
    let account = try #require(await owner.snapshot().accounts.first)
    #expect(account.groups.plan.error?.code == "provider_unavailable")
    #expect(account.groups.plan.error?.message == "Grok request failed (HTTP 401).")
    #expect(account.groups.plan.data == nil)
    #expect(!account.groups.quotas.stale && !account.groups.extraUsage.stale)
    #expect(account.groups.extraUsage.data?.presentation == "bounded")
    #expect(account.pin.lines.first?.remainingPercent == 100)
    #expect(!String(decoding: try Wire.encoder().encode(account), as: UTF8.self).contains("private upstream"))
    await owner.shutdown()
}

@Test func openAIMapsActualDurationsHiddenScopesAndCreditProvenance() throws {
    struct Expected: Decodable { var balances: Balances; var details: ResetDetails; var quotas: Quotas }
    let expected = try Wire.decoder().decode(Expected.self, from: fixture("openai-readings"))
    var groups = AccountGroups()
    let now = Date(timeIntervalSince1970: 1_915_031_000)
    for observation in try OpenAIUsage.decodeUsage(fixture("openai-usage"), at: now) { observation.apply(to: &groups, at: now) }
    let windows = try #require(groups.quotas.data?.windows)
    #expect(windows.map(\.durationSeconds) == [7200, 604800, nil])
    #expect(windows.filter(\.displayInOverview).map(\.label) == ["Weekly"])
    #expect(windows[0].resetAt == now.addingTimeInterval(3600))
    #expect(windows[0].modelId == "spark-model")
    #expect(groups.plan.data?.name == "Business Premium")
    #expect(groups.resetSummary.data?.availableCount == 3)
    #expect(groups.resetSummary.data?.applicableAvailableCount == 0)
    #expect(try Wire.encoder().encode(groups.quotas.data) == Wire.encoder().encode(expected.quotas))
    #expect(try Wire.encoder().encode(groups.balances.data) == Wire.encoder().encode(expected.balances))
    #expect(try Wire.encoder().encode(OpenAIUsage.decodeCredits(fixture("openai-credits"))) == Wire.encoder().encode(expected.details))
}

@Test func openAISummarySelectsWholeIndependentObservations() throws {
    var groups = AccountGroups()
    let start = Date(timeIntervalSince1970: 1000)
    groups.resetSummary.succeed(ResetSummary(availableCount: 3, applicableAvailableCount: 0, source: "usage"), at: start)
    groups.resetDetails.succeed(try OpenAIUsage.decodeCredits(fixture("openai-credits")), at: start.addingTimeInterval(1))
    var view = groups
    view.selectResetSummary()
    #expect(view.resetSummary.data?.source == "credit_details")
    #expect(view.resetSummary.data?.availableCount == 2)
    #expect(view.resetSummary.data?.applicableAvailableCount == nil)
    #expect(view.resetSummary.observedAt == groups.resetDetails.observedAt)
    groups.resetDetails.fail(Fault("provider_unavailable", "List failed"), at: start.addingTimeInterval(120))
    groups.resetSummary.succeed(ResetSummary(availableCount: 0, source: "usage"), at: start.addingTimeInterval(121))
    view = groups; view.selectResetSummary()
    #expect(view.resetSummary.data?.availableCount == 0)
    #expect(view.resetSummary.data?.source == "usage")
    #expect(!view.resetSummary.stale)
    #expect(view.resetDetails.stale)
    #expect(view.resetDetails.observedAt == start.addingTimeInterval(1))
    groups.resetSummary.fail(Fault("provider_unavailable", "Usage failed"), at: start.addingTimeInterval(240))
    groups.resetDetails.succeed(try OpenAIUsage.decodeCredits(Data(#"{"available_count":null,"credits":[]}"#.utf8)), at: start.addingTimeInterval(241))
    view = groups; view.selectResetSummary()
    #expect(view.resetSummary.data?.availableCount == nil)
    #expect(view.resetSummary.data?.source == "credit_details")
    #expect(!view.resetSummary.stale)
}

@Test func openAICreditsPreserveAbsenceUnlimitedAndRejectMalformed() throws {
    func balance(_ json: String) throws -> Balance? {
        var groups = AccountGroups()
        for observation in try OpenAIUsage.decodeUsage(Data(json.utf8), at: Date()) { observation.apply(to: &groups, at: Date()) }
        return groups.balances.data?.items.first
    }
    #expect(try balance(#"{"credits":null}"#) == nil)
    #expect(try balance(#"{"credits":{"unlimited":true}}"#)?.unlimited == true)
    #expect(try balance(#"{"credits":{"unlimited":true}}"#)?.quantity == nil)
    #expect(try balance(#"{"credits":{"has_credits":false}}"#)?.quantity == "0")
    #expect(try balance(#"{"credits":{}}"#)?.quantity == nil)
    for json in ["{}", #"{"credits":{"balance":"bad"}}"#, #"{"credits":{"balance":"12bad"}}"#, #"{"rate_limit":{"primary_window":{"used_percent":"bad"}}}"#] {
        #expect(throws: Fault.self) { try balance(json) }
    }
    #expect(throws: Fault.self) { try OpenAIUsage.decodeCredits(Data(#"{"credits":null}"#.utf8)) }
    #expect(throws: Fault.self) { try OpenAIUsage.decodeCredits(Data(#"{"available_count":-1,"credits":[]}"#.utf8)) }
    for expiry in [#""bad""#, "42", "{}"] {
        let details = try OpenAIUsage.decodeCredits(Data("{\"credits\":[{\"id\":\"unknown\",\"expires_at\":\(expiry)}]}".utf8))
        #expect(details.credits[0].expiry.kind == "unknown")
        #expect(details.credits[0].available == nil)
    }
}

private final class OpenAIProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        #expect(request.httpMethod == "GET")
        #expect(request.httpBody == nil)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer shared")
        let workspace = request.value(forHTTPHeaderField: "ChatGPT-Account-Id")
        #expect(["personal", "work"].contains(workspace))
        #expect([OpenAIUsage.endpoint, OpenAIUsage.creditsEndpoint].contains(request.url))
        let json = request.url == OpenAIUsage.creditsEndpoint ? "{\"available_count\":\(workspace == "work" ? 0 : 2),\"credits\":[]}" : "{\"rate_limit\":{\"primary_window\":{\"used_percent\":\(workspace == "work" ? 100 : 20),\"limit_window_seconds\":604800}}}"
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Test func openAIWorkspacesNeverShareUsageOrDetails() async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [OpenAIProtocol.self]
    let client = OpenAIUsage(session: URLSession(configuration: config))
    let owner = TallyOwner(clock: { Date() }, inventory: {
        InventoryRead(databaseIdentity: "openai-db", credentials: [
            StoredCredential(storedID: "p", name: "Personal", key: "shared", provider: "openai", workspace: "personal"),
            StoredCredential(storedID: "w", name: "Work", key: "shared", provider: "openai", workspace: "work")
        ])
    }, collections: { client.jobs(access: $0.key, workspace: $0.workspace) }, collect: { _ in throw Fault("unexpected", "Go is not used") })
    try await owner.refresh(); await owner.waitForCollection()
    let accounts = await owner.snapshot().accounts
    #expect(accounts.count == 2)
    #expect(accounts.map { $0.groups.quotas.data?.windows.first?.usedPercent } == [20, 100])
    #expect(accounts.map { $0.groups.resetSummary.data?.availableCount } == [2, 0])
    #expect(accounts.allSatisfy { $0.groups.resetSummary.data?.source == "credit_details" })
    for job in client.jobs(access: "shared", workspace: nil) {
        do { _ = try await job.run(); Issue.record("Missing workspace sent a request") }
        catch let fault as Fault { #expect(fault.code == "credentials_unavailable") }
    }
    await owner.shutdown()
}

@Test func decodesSharedWireFixture() throws {
    let refresh = try Wire.decoder().decode(RefreshResponse.self, from: fixture("refresh"))
    #expect(refresh.accounts.map { $0.schedule.state } == ["started", "joined", "deferred", "blocked"])
    #expect(refresh.accounts[2].schedule.nextAttemptAt == refresh.accounts[2].schedule.reason?.retryAt)
    #expect(refresh.activity.state == "started")
    let response = try Wire.decoder().decode(AccountsResponse.self, from: fixture("accounts"))
    #expect(response.accounts[0].pin.lines.count == 2)
    #expect(response.accounts[0].groups.quotas.data?.windows[1].remainingPercent == nil)
    #expect(response.accounts[0].groups.quotas.data?.windows[2].usedPercent == 0)
    #expect(response.accounts[0].groups.quotas.stale)
    #expect(response.accounts[0].groups.quotas.error?.code == "provider_unavailable")
}

@Test func mapsGoWithoutInventingTiming() throws {
    let valid = try GoUsage.decode(fixture("go-valid"))
    #expect(valid.windows.map(\.durationSeconds) == [18_000, 604_800, nil])
    #expect(valid.windows[0].usedPercent == 12.5)
    #expect(valid.windows[0].resetAt != nil)
    #expect(try GoUsage.decode(fixture("go-absent")).windows.isEmpty)
    #expect(throws: Fault.self) { try GoUsage.decode(fixture("go-malformed")) }
    #expect(throws: Fault.self) { try GoUsage.decode(Data(#"{"usage":{"rolling":{"status":"error","percent":10}}}"#.utf8)) }
    var unknown = try GoUsage.decode(fixture("go-unknown")).windows
    for index in unknown.indices { unknown[index].derive(at: Date(), groupStale: false) }
    #expect(unknown[0].remainingPercent == 100)
    #expect(unknown[0].resetState == "unknown")
    #expect(unknown[1].remainingPercent == nil)
    #expect(unknown[2].durationSeconds == nil)
}

@Test func anthropicNormalizesStructuredMetersAndExactMoney() throws {
    var groups = AccountGroups()
    for observation in try AnthropicUsage.decode(fixture("anthropic-usage")) { observation.apply(to: &groups, at: Date()) }
    let windows = try #require(groups.quotas.data?.windows)
    let expectedQuotas = try Wire.decoder().decode(Quotas.self, from: fixture("anthropic-quotas"))
    #expect(try Wire.encoder().encode(groups.quotas.data) == Wire.encoder().encode(expectedQuotas))
    #expect(windows.map(\.id) == ["session", "weekly_all", "weekly_scoped:fable", "weekly_scoped:sonnet", "daily"])
    #expect(windows.map(\.usedPercent) == [20, 25, 40, 7, nil])
    #expect(windows.filter(\.displayInOverview).map(\.label) == ["5-hour", "Weekly", "Fable", "daily"])
    #expect(windows[2].scope == "model")
    #expect(windows[2].modelId == nil)
    #expect(windows[2].scopeNote?.contains("up to half") == true)
    #expect(windows.last?.durationSeconds == nil)
    #expect(groups.plan.data == nil)
    #expect(groups.plan.observedAt == nil)
    let expected = try Wire.decoder().decode(ExtraUsage.self, from: fixture("anthropic-extra"))
    #expect(try Wire.encoder().encode(groups.extraUsage.data) == Wire.encoder().encode(expected))
    #expect(try AnthropicUsage.decodePlan(Data(#"{"organization":{"organization_type":"claude_team","rate_limit_tier":"default_claude_max_5x"}}"#.utf8))?.name == "Team")
    #expect(try AnthropicUsage.decodePlan(Data(#"{"organization":{"organization_type":"claude_team","rate_limit_tier":"default_claude_max_5x","seat_tier":"team_tier_1"}}"#.utf8))?.name == "Team Premium")
    #expect(try AnthropicUsage.decodePlan(Data(#"{"organization":{"organization_type":"claude_team","rate_limit_tier":"default_raven","seat_tier":"team_standard"}}"#.utf8))?.name == "Team Standard")
    #expect(try AnthropicUsage.decodePlan(Data(#"{"organization":{"rate_limit_tier":"default_claude_max_5x"}}"#.utf8)) == nil)
    #expect(try AnthropicUsage.decodePlan(Data(#"{"organization":{}}"#.utf8)) == nil)
    #expect(throws: Fault.self) { try AnthropicUsage.decodePlan(Data(#"{"organization":{"organization_type":42}}"#.utf8)) }
}

@Test func anthropicExtraUsageStatesAndMalformedResponses() throws {
    func extra(_ json: String) throws -> ExtraUsage? {
        var groups = AccountGroups()
        for observation in try AnthropicUsage.decode(Data(json.utf8)) { observation.apply(to: &groups, at: Date()) }
        return groups.extraUsage.data
    }
    #expect(try extra(#"{"extra_usage":null}"#) == nil)
    #expect(try extra(#"{"spend":{"enabled":false}}"#)?.presentation == "off")
    #expect(try extra(#"{"spend":{"enabled":true,"used":null}}"#)?.presentation == "unavailable")
    #expect(try extra(#"{"spend":{"used":{"amount_minor":0,"currency":"USD","exponent":2}}}"#)?.presentation == "unavailable")
    for limit in ["null", #"{"amount_minor":0,"currency":"USD","exponent":2}"#, #"{"amount_minor":-1,"currency":"USD","exponent":2}"#, #"{"amount_minor":100,"currency":"EUR","exponent":2}"#] {
        let result = try extra("{\"spend\":{\"enabled\":true,\"used\":{\"amount_minor\":0,\"currency\":\"USD\",\"exponent\":2},\"limit\":\(limit)}}")
        #expect(result?.presentation == "used_only")
        #expect(result?.used?.amount == "0")
        #expect(result?.remainingPercent == nil)
    }
    let legacy = try extra(#"{"extra_usage":{"is_enabled":true,"used_credits":123.45,"monthly_limit":200}}"#)
    #expect(legacy?.used?.amount == "1.2345")
    #expect(legacy?.remaining?.amount == "0.7655")
    #expect(legacy?.periodLabel == "Monthly")
    #expect(try extra(#"{"extra_usage":{"is_enabled":false,"used_credits":0,"monthly_limit":0}}"#)?.presentation == "off")
    for json in ["{}", "[]", #"{"error":"bad"}"#, #"{"five_hour":{"utilization":"bad"}}"#, #"{"five_hour":{"resets_at":"bad"}}"#, #"{"spend":{"used":{"amount_minor":1,"currency":"USD","exponent":-1}}}"#, #"{"limits":"bad"}"#] {
        #expect(throws: Fault.self) { try extra(json) }
    }
}

@Test func anthropicOwnerPreservesIndependentPlanAndScopedPins() async throws {
    let owner = TallyOwner(clock: { Date(timeIntervalSince1970: 1_915_031_000) }, inventory: {
        InventoryRead(databaseIdentity: "anthropic-db", credentials: [StoredCredential(storedID: "claude", name: "Claude", key: "secret", provider: "anthropic")])
    }, collections: { _ in [
        CollectionJob(id: "usage", groups: [.quotas, .extraUsage, .balances, .resetSummary, .resetDetails]) { try AnthropicUsage.decode(fixture("anthropic-usage")) },
        CollectionJob(id: "profile", groups: [.plan]) { throw Fault("provider_unavailable", "Profile failed.") }
    ] }, collect: { _ in throw Fault("unexpected", "Go is not used.") })
    try await owner.refresh()
    await owner.waitForCollection()
    let account = try #require(await owner.snapshot().accounts.first)
    #expect(account.groups.plan.stale)
    #expect(account.groups.plan.error?.code == "provider_unavailable")
    #expect(!account.groups.quotas.stale)
    #expect(!account.groups.extraUsage.stale)
    #expect(account.pin.lines.map(\.windowId) == ["session", "weekly_all"])
    #expect(account.groups.quotas.data?.windows[2].remainingPercent == 60)
    await owner.shutdown()
}

private final class AnthropicProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        #expect(request.httpMethod == "GET")
        #expect(request.value(forHTTPHeaderField: "anthropic-beta") == "oauth-2025-04-20")
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/json")
        #expect(request.value(forHTTPHeaderField: "User-Agent") == "claude-code/2.1.69")
        let token = request.value(forHTTPHeaderField: "Authorization")
        if token == "Bearer network" { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)); return }
        let status = request.url?.host == "claude.ai" ? 403 :
            ["Bearer rejected": 401, "Bearer cooldown": 429, "Bearer server": 500, "Bearer overloaded": 529][token ?? ""] ?? 200
        let data: Data
        if token == "Bearer malformed" { data = Data("not json".utf8) }
        else if request.url?.absoluteString == "https://api.anthropic.com/api/oauth/profile" { data = Data(#"{"organization":{"organization_type":"claude_pro"}}"#.utf8) }
        else { data = (try? fixture("anthropic-usage")) ?? Data() }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Retry-After": "600"])!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Test func anthropicHTTPUsesStoredBearerAndSanitizesFailures() async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [AnthropicProtocol.self]
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    let collector = AnthropicUsage(session: session)
    #expect(try await collector.collect(access: "valid").count == 5)
    var groups = AccountGroups()
    for observation in try await collector.planJob(access: "valid").run() { observation.apply(to: &groups, at: Date()) }
    #expect(groups.plan.data?.name == "Pro")
    for (token, code) in [("rejected", "credentials_rejected"), ("cooldown", "provider_unavailable"), ("server", "provider_unavailable"), ("overloaded", "provider_unavailable"), ("malformed", "provider_response_invalid"), ("network", "provider_unavailable")] {
        for job in [collector.job(access: token), collector.planJob(access: token)] {
            do {
                _ = try await job.run()
                Issue.record("Expected a sanitized provider failure.")
            } catch let fault as Fault {
                #expect(fault.code == code)
                #expect(fault.message.contains("Check the Account in OpenCode") == (token == "rejected"))
                if token == "cooldown" { #expect(fault.retryAt?.timeIntervalSinceNow ?? 0 > 590) }
                if token == "network" { #expect(fault.message.contains("This Mac is offline")) }
                #expect(!fault.message.contains("Bearer"))
            }
        }
    }
}

@Test func discoversReadOnlyGoInventory() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("opencode.db").path
    var db: OpaquePointer?
    #expect(sqlite3_open(path, &db) == SQLITE_OK)
    let sql = """
    CREATE TABLE credential (id TEXT, integration_id TEXT, label TEXT, value TEXT, active INTEGER, time_created INTEGER, additional TEXT);
    INSERT INTO credential VALUES ('zen', 'opencode', 'Zen first', '{"type":"key","key":"key-a"}', 1, 0, NULL);
    INSERT INTO credential VALUES ('a', 'opencode-go', 'Go Personal', '{"type":"key","key":"key-a"}', 0, 1, NULL);
    INSERT INTO credential VALUES ('b', 'opencode-go', 'WORK', '{"type":"key","key":"key-b"}', 1, 2, NULL);
    INSERT INTO credential VALUES ('c', 'opencode-go', 'Duplicate', '{"type":"key","key":"key-a"}', 1, 3, NULL);
    INSERT INTO credential VALUES ('d', 'opencode-go', 'Unsupported', '{"type":"oauth"}', 0, 4, NULL);
    INSERT INTO credential VALUES ('invalid-e', 'opencode-go', 'Whitespace key', '{"type":"key","key":"bad key"}', 0, 5, NULL);
    INSERT INTO credential VALUES ('invalid-f', 'opencode-go', 'Empty key', '{"type":"key","key":""}', 0, 6, NULL);
    INSERT INTO credential VALUES ('invalid-g', 'opencode-go', 'Missing key', '{"type":"key"}', 0, 7, NULL);
    INSERT INTO credential VALUES ('e', 'anthropic', 'Claude', '{"type":"oauth","methodID":"claude-subscription","access":"claude-a","refresh":"claude-r","expires":0,"metadata":{"accountID":42},"key":42}', 0, 5, NULL);
    INSERT INTO credential VALUES ('f', 'openai', 'Workspace A', '{"type":"oauth","methodID":"chatgpt-browser","access":"shared","refresh":"r","expires":0,"metadata":{"accountID":"workspace-a","addition":true}}', 0, 6, NULL);
    INSERT INTO credential VALUES ('g', 'openai', 'Workspace B', '{"type":"oauth","methodID":"chatgpt-browser","access":"shared","refresh":"r","expires":0,"metadata":{"accountID":"workspace-b"}}', 1, 7, NULL);
    INSERT INTO credential VALUES ('h', 'openai', 'Duplicate workspace', '{"type":"oauth","methodID":"chatgpt-headless","access":"other","refresh":"other-r","expires":0,"metadata":{"accountID":"workspace-a"}}', 1, 8, NULL);
    INSERT INTO credential VALUES ('i', 'xai', 'Grok', '{"type":"oauth","methodID":"device","access":"grok-a","refresh":"grok-r","expires":0}', 0, 9, NULL);
    INSERT INTO credential VALUES ('j', 'anthropic', 'API', '{"type":"key","key":"api-key"}', 1, 10, NULL);
    INSERT INTO credential VALUES ('k', 'openai', 'Unsupported method', '{"type":"oauth","methodID":"other"}', 1, 11, NULL);
    INSERT INTO credential VALUES ('l', 'mcp', 'MCP', 'invalid', 1, 12, NULL);
    INSERT INTO credential VALUES ('m', 'opencode', 'Console', '{"type":"oauth","methodID":"device","access":"console-a","refresh":"console-r","expires":0,"metadata":{"server":"https://opencode.ai/console","orgID":"org"}}', 0, 13, NULL);
    INSERT INTO credential VALUES ('n', 'opencode', 'Console other method', '{"type":"oauth","methodID":"other","access":"x","refresh":"y","expires":0}', 0, 14, NULL);
    """
    #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
    sqlite3_close(db)
    let before = try Data(contentsOf: URL(fileURLWithPath: path))
    let credentials = try OpenCodeInventory(path: path).read().credentials
    #expect(credentials.map(\.name) == ["Go Personal", "WORK", "Claude", "Workspace A", "Workspace B", "Grok", "Console"])
    #expect(credentials.prefix(2).map(\.key) == ["key-a", "key-b"])
    #expect(credentials[2].expiresAt == Date(timeIntervalSince1970: 0))
    #expect(credentials[0].expiresAt == nil)
    // A Console sign-in reads Go usage, but OpenCode selects it through the Console integration.
    #expect(credentials[6].provider == "opencode-go" && credentials[6].integration == "opencode" && credentials[6].key == "console-a")
    #expect(credentials[0].integration == "opencode-go")
    // OpenCode ranks active, creation time, then ID across all methods, before Tally filters subscriptions.
    #expect(credentials.map(\.active) == [true, false, false, false, false, true, false])
    #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == before)
    #expect(throws: Fault.self) { try OpenCodeInventory(path: path + "-missing").read() }
    #expect(!FileManager.default.fileExists(atPath: path + "-missing"))
    #expect(OpenCodeInventory.defaultPath(environment: ["XDG_DATA_HOME": "/data", "OPENCODE_DB": "custom.db"], home: "/home") == "/data/opencode/custom.db")
    #expect(OpenCodeInventory.defaultPath(environment: ["OPENCODE_DB": "/custom.db"], home: "/home") == "/custom.db")
}

final class SelectionScenario: @unchecked Sendable {
    private let lock = NSLock()
    private var active = "a"
    private var calls = 0
    var loseResponse = false
    func read() -> InventoryRead {
        lock.withLock {
            InventoryRead(databaseIdentity: "selection", credentials: ["a", "b"].map {
                StoredCredential(storedID: $0, name: $0, key: "synthetic-" + $0, active: active == $0)
            } + [StoredCredential(storedID: "other", name: "Other provider", key: "other", provider: "xai", active: true)])
        }
    }
    func activate(_ credential: StoredCredential) throws {
        try lock.withLock {
            calls += 1; active = credential.storedID
            if loseResponse { throw Fault("account_switch_unconfirmed", "Synthetic response loss") }
        }
    }
    func count() -> Int { lock.withLock { calls } }
    func owner() -> TallyOwner {
        TallyOwner(clock: { Date() }, activate: { credential, _ in try self.activate(credential) }, inventory: { self.read() }, collect: { _ in throw Fault("unused", "No provider request expected") })
    }
}

@Test func accountSelectionSharesOwnerAndDoesNotReplayLostResponses() async throws {
    let scenario = SelectionScenario()
    let owner = scenario.owner()
    _ = try await owner.refresh(accountIDs: [])
    let before = await owner.snapshot()
    let target = try #require(before.accounts.first(where: { $0.name == "b" }))
    let switched = try await owner.activate(accountID: target.id)
    #expect(switched.accounts.filter { $0.active == true }.map(\.name).sorted() == ["Other provider", "b"])
    #expect(switched.accounts.map(\.id) == before.accounts.map(\.id))
    #expect(switched.accounts.map(\.pinned) == before.accounts.map(\.pinned))
    _ = try await owner.activate(accountID: target.id)
    #expect(scenario.count() == 1)
    await #expect(throws: Fault.self) { try await owner.activate(accountID: "missing") }
    #expect(scenario.count() == 1)
    await owner.shutdown()

    let lost = SelectionScenario(); lost.loseResponse = true
    let lostOwner = lost.owner()
    _ = try await lostOwner.refresh(accountIDs: [])
    let lostTarget = try #require(await lostOwner.snapshot().accounts.first(where: { $0.name == "b" }))
    await #expect(throws: Fault.self) { try await lostOwner.activate(accountID: lostTarget.id) }
    #expect(await lostOwner.snapshot().accounts.first(where: { $0.id == lostTarget.id })?.active == true)
    #expect(lost.count() == 1)
    await lostOwner.shutdown()
}

@Test func accountSelectionUsesAuthenticatedOpenCodeAPIAndChecksDatabase() async throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let state = home.appendingPathComponent(".local/state/opencode")
    let data = home.appendingPathComponent(".local/share/opencode")
    try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
    let database = data.appendingPathComponent("opencode.db")
    try Data().write(to: database)
    try Data(#"{"url":"http://127.0.0.1:4096","password":"synthetic-password"}"#.utf8).write(to: state.appendingPathComponent("service.json"))
    let anthropic = StoredCredential(storedID: "cred_claude", name: "Personal", key: "access", provider: "anthropic")
    let credential = StoredCredential(storedID: "cred_test", name: "Test", key: "private", integration: "opencode-go")
    let console = StoredCredential(storedID: "cred_console", name: "Console", key: "access", integration: "opencode")
    let selection = OpenCodeSelection(environment: [:], home: home.path, send: { request in
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Basic " + Data("opencode:synthetic-password".utf8).base64EncodedString())
        #expect(request.httpBody == nil)
        let url = try #require(request.url)
        if request.httpMethod == "GET" {
            if url.path == "/api/integration/anthropic" {
                return (Data(), HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!)
            }
            #expect(url.path == "/api/credential")
            return (Data(#"{"data":[{"id":"cred_claude","integrationID":"anthropic"},{"id":"cred_test","integrationID":"opencode-go"},{"id":"cred_console","integrationID":"opencode"}]}"#.utf8),
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        #expect(request.httpMethod == "POST")
        #expect(["/api/credential/cred_claude/activate", "/api/credential/cred_test/activate", "/api/credential/cred_console/activate"].contains(url.path))
        return (Data(), HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!)
    })
    try await selection.activate(anthropic, databasePath: database.path)
    try await selection.activate(credential, databasePath: database.path)
    try await selection.activate(console, databasePath: database.path)
    let missing = StoredCredential(storedID: "cred_missing", name: "Missing", key: "access", provider: "anthropic")
    await #expect(throws: Fault.self) { try await selection.activate(missing, databasePath: database.path) }
    let other = home.appendingPathComponent("copy.db"); try Data().write(to: other)
    await #expect(throws: Fault.self) { try await selection.activate(credential, databasePath: other.path) }
    try FileManager.default.removeItem(at: state.appendingPathComponent("service.json"))
    await #expect(throws: Fault.self) { try await selection.activate(credential, databasePath: database.path) }
}

@Test func accountSelectionSerializesCommandsAndHidesUnconfirmedState() async throws {
    let scenario = SelectionScenario()
    let (started, start) = AsyncStream<Void>.makeStream()
    let (released, release) = AsyncStream<Void>.makeStream()
    let owner = TallyOwner(clock: { Date() }, activate: { credential, _ in
        start.yield(()); start.finish()
        for await _ in released { break }
        try scenario.activate(credential)
    }, inventory: { scenario.read() }, collect: { _ in throw Fault("unused", "No provider requests expected") })
    _ = try await owner.refresh(accountIDs: [])
    let target = try #require(await owner.snapshot().accounts.first(where: { $0.name == "b" }))
    let pending = Task { try await owner.activate(accountID: target.id) }
    for await _ in started { break }
    #expect(await owner.snapshot().accounts.allSatisfy { $0.active == nil })
    await #expect(throws: Fault.self) { try await owner.activate(accountID: target.id) }
    release.yield(()); release.finish()
    #expect(try await pending.value.accounts.first(where: { $0.id == target.id })?.active == true)
    #expect(scenario.count() == 1)
    await owner.shutdown()
}

private final class Scenario: @unchecked Sendable {
    private let lock = NSLock()
    private var currentTime = Date(timeIntervalSince1970: 1_915_017_600)
    private var failed = false
    private var calls = 0
    func now() -> Date { lock.withLock { currentTime } }
    func advanceAndFail() { lock.withLock { currentTime += 60; failed = true } }
    func fetch() throws -> GoObservation {
        let failed = lock.withLock { calls += 1; return self.failed }
        if failed { throw Fault("provider_unavailable", "Sanitized provider failure.") }
        return try GoUsage.decode(fixture("go-valid"))
    }
    func count() -> Int { lock.withLock { calls } }
}

@Test func cachedReadsFailureAndRefreshContract() async throws {
    let scenario = Scenario()
    let owner = TallyOwner(clock: { scenario.now() }, inventory: {
        InventoryRead(databaseIdentity: "test-db", credentials: [StoredCredential(storedID: "cred-secret", name: "Fixture Go", key: "test-secret")])
    }, collect: { _ in try scenario.fetch() })
    #expect(await owner.snapshot().accounts.isEmpty)
    #expect(scenario.count() == 0)
    let refresh = try await owner.refresh()
    #expect(refresh.accounts.first?.schedule.state == "started")
    await owner.waitForCollection()
    let first = await owner.snapshot()
    #expect(first.accounts[0].groups.quotas.data?.windows[0].remainingPercent == 87.5)
    #expect(first.accounts[0].groups.plan.data?.name == "Go")
    #expect(first.accounts[0].groups.extraUsage.observedAt != nil)
    #expect(first.accounts[0].groups.extraUsage.data == nil)
    let wire = try Wire.encoder().encode(first)
    #expect(!String(decoding: wire, as: UTF8.self).contains("test-secret"))
    #expect(!String(decoding: wire, as: UTF8.self).contains("cred-secret"))
    #expect(try Wire.decoder().decode(AccountsResponse.self, from: wire).accounts.count == 1)
    #expect(try Wire.decoder().decode(AccountsResponse.self, from: wire).accounts[0].groups.quotas.data?.windows[0].resetAt == first.accounts[0].groups.quotas.data?.windows[0].resetAt)
    let object = try #require(JSONSerialization.jsonObject(with: wire) as? [String: Any])
    let account = try #require((object["accounts"] as? [[String: Any]])?.first)
    let groups = try #require(account["groups"] as? [String: [String: Any]])
    #expect(groups["extraUsage"]?["data"] is NSNull)
    #expect(groups["quotas"]?["error"] is NSNull)
    _ = await owner.snapshot(); _ = try await owner.account(id: first.accounts[0].id)
    #expect(scenario.count() == 1)
    await owner.wake(); await owner.waitForCollection()
    #expect(scenario.count() == 1)
    scenario.advanceAndFail()
    try await owner.refresh()
    await owner.waitForCollection()
    let failed = await owner.snapshot().accounts[0].groups.quotas
    #expect(failed.stale)
    #expect(failed.observedAt == first.accounts[0].groups.quotas.observedAt)
    #expect(failed.data?.windows[0].remainingPercent == 87.5)
    #expect(failed.error?.code == "provider_unavailable")
    await owner.shutdown()
    #expect(await owner.snapshot().status.owner == "shutting_down")
}

@Test func resetPassageDoesNotReplenish() throws {
    var window = try GoUsage.decode(fixture("go-valid")).windows[0]
    window.derive(at: window.resetAt!.addingTimeInterval(1), groupStale: false)
    #expect(window.stale)
    #expect(window.resetState == "passed")
    #expect(window.remainingPercent == 87.5)
    #expect(window.pacing == nil)
}

private final class InventoryScenario: @unchecked Sendable {
    private let lock = NSLock()
    private var value = InventoryRead(databaseIdentity: "database-a", credentials: [])
    private var failure = false
    func read() throws -> InventoryRead {
        try lock.withLock {
            if failure { throw Fault("inventory_schema_incompatible", "Synthetic schema failure.") }
            return value
        }
    }
    func set(_ credentials: [StoredCredential], database: String = "database-a") {
        lock.withLock { value = InventoryRead(databaseIdentity: database, credentials: credentials); failure = false }
    }
    func fail() { lock.withLock { failure = true } }
}

@Test func identityPreferencesSurviveRestartRemovalAndNamespaceSwitches() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let storage = directory.appendingPathComponent("accounts.json")
    let scenario = InventoryScenario()
    let owner = TallyOwner(clock: { Date() }, storageURL: storage, inventory: { try scenario.read() }, collect: { _ in try GoUsage.decode(fixture("go-valid")) })
    scenario.fail()
    await #expect(throws: Fault.self) { try await owner.refresh() }
    scenario.set([])
    try await owner.refresh()
    let entries = (0..<8).map { StoredCredential(storedID: "row-\($0)", name: "Account \($0)", key: "secret-\($0)") }
    scenario.set(entries.reversed())
    try await owner.refresh()
    await owner.waitForCollection()
    let first = await owner.snapshot()
    #expect(first.accounts.map(\.identityColorIndex) == [0, 1, 2, 3, 4, 5, 0, 1])
    #expect(first.accounts.map(\.pinOrder) == Array(0..<8).map(Optional.some))
    let pins = [first.accounts[4].id, first.accounts[0].id]
    try await owner.setPins(pins)
    try await owner.setIdentityColor(accountID: first.accounts[0].id, index: 4)
    await #expect(throws: Fault.self) { try await owner.setIdentityColor(accountID: first.accounts[0].id, index: 6) }
    await #expect(throws: Fault.self) { try await owner.setIdentityColor(accountID: "missing", index: 0) }
    var renamed = entries
    renamed[0].name = "VERBATIM Renamed"
    scenario.set(renamed + [StoredCredential(storedID: "new", name: "Later", key: "new-secret")])
    try await owner.refresh(accountIDs: [])
    let changed = await owner.snapshot()
    #expect(changed.accounts.filter(\.pinned).map(\.id) == pins)
    #expect(changed.accounts.first(where: { $0.name == "VERBATIM Renamed" })?.id == first.accounts[0].id)
    #expect(changed.accounts.first(where: { $0.name == "Later" })?.pinned == false)
    #expect(changed.accounts.first(where: { $0.name == "Later" })?.identityColorIndex == 2)
    scenario.fail()
    await #expect(throws: Fault.self) { try await owner.refresh() }
    let failed = await owner.snapshot()
    #expect(failed.accounts.count == 9)
    #expect(failed.status.inventory.stale)
    #expect(failed.accounts.allSatisfy { $0.groups.quotas.stale })
    scenario.set(entries, database: "database-b")
    try await owner.refresh(accountIDs: [])
    let other = await owner.snapshot()
    #expect(other.status.inventory.data?.namespaceId != first.status.inventory.data?.namespaceId)
    #expect(Set(other.accounts.map(\.id)).isDisjoint(with: first.accounts.map(\.id)))
    #expect(other.accounts.allSatisfy { $0.groups.quotas.data == nil && $0.pinned })
    scenario.set(renamed + [StoredCredential(storedID: "new", name: "Later", key: "new-secret")])
    try await owner.refresh(accountIDs: [])
    let returned = await owner.snapshot()
    #expect(returned.accounts.filter(\.pinned).map(\.id) == pins)
    #expect(returned.accounts[0].groups.quotas.data != nil)
    #expect(returned.accounts[0].groups.quotas.stale)
    await owner.shutdown()
    var legacy = AccountIdentityStore(url: storage)
    for key in legacy.state.namespaces.keys { legacy.state.namespaces[key]?.pinnedOrder = nil }
    try legacy.save()
    let restarted = TallyOwner(clock: { Date() }, storageURL: storage, inventory: { try scenario.read() }, collect: { _ in throw Fault("unexpected", "No collection expected.") })
    try await restarted.refresh(accountIDs: [])
    #expect(await restarted.snapshot().accounts.map(\.id) == returned.accounts.map(\.id))
    #expect(await restarted.snapshot().accounts.filter(\.pinned).map(\.id) == pins)
    scenario.set(Array(renamed.dropFirst()))
    try await restarted.refresh(accountIDs: [])
    #expect(await restarted.snapshot().accounts.contains { $0.id == first.accounts[0].id } == false)
    scenario.set(renamed)
    try await restarted.refresh(accountIDs: [])
    let restored = try await restarted.account(id: first.accounts[0].id).account
    #expect(!restored.pinned && restored.pinOrder == nil)
    #expect(restored.identityColorIndex == 4)
    #expect(restored.groups.quotas.data == nil)
    let saved = try String(contentsOf: storage, encoding: .utf8)
    #expect(!saved.contains("secret-0") && !saved.contains("row-0"))
    try await restarted.setPins([])
    #expect(await restarted.snapshot().accounts.allSatisfy { !$0.pinned && $0.pinOrder == nil })
}

@Test(arguments: ["anthropic", "xai"]) func chosenPreferencesSurviveRestartWithRotatedCredentials(provider: String) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let storage = directory.appendingPathComponent("accounts.json")
    let scenario = InventoryScenario()
    var credential = StoredCredential(storedID: "stable-row", name: "Personal", key: "access", provider: provider, refresh: "refresh")
    let companion = StoredCredential(storedID: "companion", name: "Work", key: "companion-access", provider: provider, refresh: "companion-refresh")
    scenario.set([credential, companion])
    let owner = TallyOwner(clock: { Date() }, storageURL: storage, inventory: { try scenario.read() }, collect: { _ in throw Fault("unexpected", "No collection expected.") })
    try await owner.refresh(accountIDs: [])
    let original = try #require(await owner.snapshot().accounts.first)
    let companionID = try #require(await owner.snapshot().accounts.last?.id)
    try await owner.setPins([companionID, original.id])
    try await owner.setIdentityColor(accountID: original.id, index: 4)
    try await owner.setWarmup(accountID: original.id, enabled: true, model: provider + "/cheap")
    await owner.shutdown()
    credential.key = "rotated-access"; credential.refresh = "rotated-refresh"
    scenario.set([credential, companion])
    let restarted = TallyOwner(clock: { Date() }, storageURL: storage, inventory: { try scenario.read() }, collect: { _ in throw Fault("unexpected", "No collection expected.") })
    try await restarted.refresh(accountIDs: [])
    let restored = try #require(await restarted.snapshot().accounts.first { $0.name == "Personal" })
    #expect(restored.id != original.id)
    #expect(restored.identityColorIndex == 4)
    #expect(restored.pinned && restored.pinOrder == 1)
    #expect(await restarted.warmupStatuses()[restored.id]?.enabled == true)
    #expect(await restarted.warmupStatuses()[restored.id]?.model == provider + "/cheap")
    #expect(await restarted.snapshot().accounts.filter(\.pinned).map(\.id) == [companionID, restored.id])
    credential.key = "live-access"; credential.refresh = "live-refresh"; credential.name = "Renamed"
    scenario.set([credential, companion])
    try await restarted.refresh(accountIDs: [])
    let rotated = try #require(await restarted.snapshot().accounts.first { $0.name == "Renamed" })
    #expect(rotated.id != restored.id)
    #expect(rotated.pinned && rotated.pinOrder == 1)
    #expect(await restarted.warmupStatuses()[rotated.id]?.enabled == true)
    try await restarted.setWarmup(accountID: rotated.id, enabled: false, model: provider + "/cheap")
    try await restarted.setPins([companionID])
    await restarted.shutdown()
    credential.key = "unpinned-access"; credential.refresh = "unpinned-refresh"
    var unrelated = credential
    unrelated.storedID = "other-row"; unrelated.key = "other-access"; unrelated.refresh = "other-refresh"; unrelated.name = "Unrelated"
    scenario.set([credential, companion, unrelated])
    let unpinnedRestart = TallyOwner(clock: { Date() }, storageURL: storage, inventory: { try scenario.read() }, collect: { _ in throw Fault("unexpected", "No collection expected.") })
    try await unpinnedRestart.refresh(accountIDs: [])
    let other = try #require(await unpinnedRestart.snapshot().accounts.first { $0.name == "Unrelated" })
    #expect(!other.pinned && other.pinOrder == nil)
    #expect(await unpinnedRestart.warmupStatuses()[other.id] == nil)
    let disabled = try #require(await unpinnedRestart.snapshot().accounts.first { $0.name == "Renamed" })
    #expect(await unpinnedRestart.warmupStatuses()[disabled.id]?.enabled == false)
    #expect(await unpinnedRestart.snapshot().accounts.filter(\.pinned).map(\.id) == [companionID])
    scenario.set([credential], database: "other-database")
    try await unpinnedRestart.refresh(accountIDs: [])
    #expect(await unpinnedRestart.snapshot().accounts.first?.identityColorIndex == 0)
    #expect(await unpinnedRestart.warmupStatuses().isEmpty)
    await unpinnedRestart.shutdown()
}

@Test func warmupLegacySettingsRetainPausedAttemptsAcrossRotation() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let storage = directory.appendingPathComponent("accounts.json")
    let scenario = InventoryScenario()
    var credential = StoredCredential(storedID: "stable-row", name: "Personal", key: "access", provider: "anthropic", refresh: "refresh")
    scenario.set([credential])
    let owner = TallyOwner(clock: { Date() }, storageURL: storage, inventory: { try scenario.read() }, collect: { _ in throw Fault("unused", "No collection expected") })
    try await owner.refresh(accountIDs: [])
    let original = try #require(await owner.snapshot().accounts.first?.id)
    try await owner.setWarmup(accountID: original, enabled: true, model: "anthropic/haiku")
    await owner.shutdown()
    var legacy = AccountIdentityStore(url: storage)
    let namespace = try #require(legacy.state.namespaces.keys.first)
    var paused = try #require(legacy.state.namespaces[namespace]?.warmups?[original])
    paused.lastAttemptAt = Date(timeIntervalSince1970: 1_900_000_000)
    paused.nextAt = Date(timeIntervalSince1970: 1_900_018_000)
    paused.suspended = true
    paused.message = "Interrupted message; resume explicitly"
    paused.promptIndex = 3
    legacy.state.namespaces[namespace]?.warmups?[original] = paused
    legacy.state.namespaces[namespace]?.warmupAccountsByCredential = nil
    try legacy.save()
    let migrated = TallyOwner(clock: { Date() }, storageURL: storage, warmupSend: { _ in Issue.record("Rotating tokens must not replay a paused attempt") }, inventory: { try scenario.read() }, collect: { _ in throw Fault("unused", "No collection expected") })
    try await migrated.refresh(accountIDs: [])
    #expect(await migrated.warmupStatuses()[original] == paused)
    credential.key = "new-access"; credential.refresh = "new-refresh"
    scenario.set([credential])
    try await migrated.refresh(accountIDs: [])
    let rotated = try #require(await migrated.snapshot().accounts.first?.id)
    #expect(rotated != original)
    #expect(await migrated.warmupStatuses()[rotated] == paused)
    #expect(await migrated.warmupStatuses()[original] == nil)
    await migrated.tick(); await migrated.waitForWarmup()
    #expect(await migrated.warmupReadings()[rotated]?.needsAttention == true)
    await migrated.shutdown()
}

@Test func warmupRowMappingDoesNotCrossOpenAIWorkspaces() async throws {
    let scenario = InventoryScenario()
    var credential = StoredCredential(storedID: "stable-row", name: "Selected", key: "access", provider: "openai", workspace: "personal")
    scenario.set([credential])
    let owner = TallyOwner(clock: { Date() }, inventory: { try scenario.read() }, collect: { _ in throw Fault("unused", "No collection expected") })
    try await owner.refresh(accountIDs: [])
    let original = try #require(await owner.snapshot().accounts.first?.id)
    try await owner.setWarmup(accountID: original, enabled: true, model: "openai/small")
    credential.workspace = "work"
    scenario.set([credential])
    try await owner.refresh(accountIDs: [])
    let changed = try #require(await owner.snapshot().accounts.first?.id)
    #expect(changed != original)
    #expect(await owner.warmupReadings()[changed]?.enabled == false)
    await owner.shutdown()
}

@Test func unpinnedOrderSurvivesRestartAndTokenRotation() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let storage = directory.appendingPathComponent("accounts.json")
    let scenario = InventoryScenario()
    var entries = ["anthropic", "openai", "opencode-go", "xai"].map {
        StoredCredential(storedID: $0, name: $0, key: "access-\($0)", provider: $0, refresh: "refresh-\($0)")
    }
    scenario.set(entries)
    let owner = TallyOwner(clock: { Date() }, storageURL: storage, inventory: { try scenario.read() }, collect: { _ in throw Fault("unexpected", "No collection expected.") })
    try await owner.refresh(accountIDs: [])
    let first = await owner.snapshot().accounts
    let pinned = first[1].id
    try await owner.setPins([pinned])
    let ordered = Array(first.filter { $0.id != pinned }.reversed())
    try await owner.setUnpinnedOrder(ordered.map(\.id))
    #expect(await owner.snapshot().accounts.filter { !$0.pinned }.map(\.id) == ordered.map(\.id))
    #expect(await owner.snapshot().accounts.filter(\.pinned).map(\.id) == [pinned])
    for invalid in [[], [pinned], [ordered[0].id, ordered[0].id, ordered[1].id]] {
        await #expect(throws: Fault.self) { try await owner.setUnpinnedOrder(invalid) }
    }
    await owner.shutdown()
    entries[0].key = "rotated-access"; entries[0].refresh = "rotated-refresh"
    scenario.set(entries)
    let restarted = TallyOwner(clock: { Date() }, storageURL: storage, inventory: { try scenario.read() }, collect: { _ in throw Fault("unexpected", "No collection expected.") })
    try await restarted.refresh(accountIDs: [])
    let restored = await restarted.snapshot().accounts
    #expect(restored.filter { !$0.pinned }.map(\.provider) == ordered.map(\.provider))
    #expect(restored.filter(\.pinned).map(\.id) == [pinned])
    try FileManager.default.removeItem(at: storage)
    try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: false)
    await #expect(throws: Fault.self) { try await restarted.setUnpinnedOrder(Array(restored.filter { !$0.pinned }.map(\.id).reversed())) }
    #expect(await restarted.snapshot().accounts.map(\.id) == restored.map(\.id))
    try FileManager.default.removeItem(at: storage)
    await restarted.shutdown()
}

@Test func oauthContinuityAndCommandEvidenceRemainConservative() async throws {
    let scenario = InventoryScenario()
    let owner = TallyOwner(clock: { Date() }, inventory: { try scenario.read() }, collect: { _ in throw Fault("unexpected", "Only Go collects in this slice.") })
    let claude = StoredCredential(storedID: "a", name: "same", key: "access", provider: "anthropic", refresh: "refresh")
    let workspace = StoredCredential(storedID: "b", name: "Same", key: "openai-access", provider: "openai", refresh: "openai-refresh", workspace: "workspace")
    scenario.set([workspace, claude])
    try await owner.refresh()
    let first = await owner.snapshot()
    #expect(first.accounts.map(\.provider) == ["anthropic", "openai"])
    let claudeID = first.accounts[0].id
    let openaiID = first.accounts[1].id
    let evidence = try await owner.identityEvidence(accountID: openaiID)
    var refreshed = claude; refreshed.key = "new-access"
    var openai = workspace; openai.key = "new-openai-access"; openai.refresh = "new-openai-refresh"
    scenario.set([refreshed, openai])
    try await owner.refresh(accountIDs: [])
    #expect(await owner.snapshot().accounts.map(\.id) == [claudeID, openaiID])
    #expect(try await owner.identityEvidence(accountID: openaiID).relation(to: evidence) == .same)
    refreshed.key = "replacement-access"; refreshed.refresh = "replacement-refresh"
    openai.workspace = "other-workspace"
    scenario.set([refreshed, openai])
    await #expect(throws: Fault.self) { try await owner.refresh(accountIDs: [openaiID]) }
    let replacement = await owner.snapshot()
    #expect(Set(replacement.accounts.map(\.id)).isDisjoint(with: first.accounts.map(\.id)))
    #expect(replacement.accounts.allSatisfy { $0.pinned && $0.groups.quotas.data == nil })
    #expect(openai.evidence.relation(to: evidence) == .different)
    #expect(refreshed.evidence.relation(to: claude.evidence) == .uncertain)
    var unknownWorkspace = workspace; unknownWorkspace.workspace = nil
    #expect(unknownWorkspace.evidence.relation(to: evidence) == .uncertain)
    scenario.set([workspace], database: "other-db")
    try await owner.refresh(accountIDs: [])
    let crossNamespace = try #require(await owner.snapshot().accounts.first)
    #expect(crossNamespace.id != openaiID)
    #expect(try await owner.identityEvidence(accountID: crossNamespace.id).relation(to: evidence) == .same)
}

@Test(arguments: [0, -1, 1]) func preferencesSurviveDeviceRenumberingAndLegacyMigration(deviceOffset: Int) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let database = directory.appendingPathComponent("opencode.db")
    let storage = directory.appendingPathComponent("accounts.json")
    var db: OpaquePointer?
    #expect(sqlite3_open(database.path, &db) == SQLITE_OK)
    #expect(sqlite3_exec(db, "CREATE TABLE credential (id TEXT, label TEXT, value TEXT, integration_id TEXT, time_created INTEGER, active INTEGER); INSERT INTO credential VALUES ('a', 'Alpha', '{\"type\":\"key\",\"key\":\"synthetic-a\"}', 'opencode-go', 1, 1), ('b', 'Beta', '{\"type\":\"key\",\"key\":\"synthetic-b\"}', 'opencode-go', 2, 0), ('c', 'Gamma', '{\"type\":\"key\",\"key\":\"synthetic-c\"}', 'opencode-go', 3, 0);", nil, nil, nil) == SQLITE_OK)
    #expect(sqlite3_exec(db, "CREATE TABLE session_v2 (id TEXT, fork_session_id TEXT, fork_boundary TEXT, time_created INTEGER); CREATE TABLE session_message (id TEXT, session_id TEXT, type TEXT, seq INTEGER, time_created INTEGER, data TEXT);", nil, nil, nil) == SQLITE_OK)
    sqlite3_close(db)
    let attributes = try FileManager.default.attributesOfItem(atPath: database.path)
    let device = try #require(attributes[.systemNumber] as? NSNumber).intValue
    let inode = try #require(attributes[.systemFileNumber] as? NSNumber)
    let created = try #require(attributes[.creationDate] as? Date).timeIntervalSince1970
    let volume = try #require(database.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString)
    let stable = identityDigest("\(volume):\(inode):\(created)")
    let legacy = identityDigest("\(device + deviceOffset):\(inode):\(created)")
    let previousDevice = identityDigest("\(device + 1):\(inode):\(created)")
    let entries = ["a", "b", "c"].map { StoredCredential(storedID: $0, name: $0.uppercased(), key: "synthetic-\($0)") }
    let original = TallyOwner(clock: { Date() }, storageURL: storage, inventory: {
        InventoryRead(databaseIdentity: legacy, credentials: entries)
    }, collect: { _ in throw Fault("unexpected", "No provider requests expected.") })
    try await original.refresh(accountIDs: [])
    let accounts = await original.snapshot().accounts
    try await original.setPins([accounts[1].id])
    try await original.setIdentityColor(accountID: accounts[0].id, index: 5)
    try await original.setUnpinnedOrder([accounts[2].id, accounts[0].id])
    try await original.setWarmup(accountID: accounts[0].id, enabled: true, model: "opencode-go/cheap")
    await original.waitForCollection()
    var history = AccountIdentityStore(url: storage)
    var older = try #require(history.state.namespaces[legacy])
    older.observedAt = .distantPast
    older.pinnedOrder = []
    older.warmups = [:]
    let olderDevice = deviceOffset == 0 ? device + 2 : device
    history.state.namespaces[identityDigest("\(olderDevice):\(inode):\(created)")] = older
    try history.save()
    // Start a new owner without shutdown: every user change must already be on disk.
    let migrated = TallyOwner(databasePath: database.path, appBuild: "updated-build", storageURL: storage)
    try await migrated.refresh(accountIDs: [])
    await migrated.waitForCollection()
    #expect(await migrated.snapshot().accounts.map(\.id) == [accounts[1].id, accounts[2].id, accounts[0].id])
    #expect(await migrated.activityResponse().activity.error == nil)
    #expect(await migrated.activityResponse().activity.data != nil)
    var saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: storage)) as? [String: Any])
    var namespaces = try #require(saved["namespaces"] as? [String: [String: Any]])
    var namespace = try #require(namespaces[legacy])
    namespaces[legacy] = nil
    #expect(namespace["databaseFileIdentity"] as? String == stable)
    // Replay the on-disk state from a boot with a different device number.
    namespace["databaseFileIdentity"] = stable
    namespaces[previousDevice] = namespace
    saved["namespaces"] = namespaces
    try JSONSerialization.data(withJSONObject: saved).write(to: storage, options: .atomic)
    let rebooted = TallyOwner(databasePath: database.path, appBuild: "reinstalled-build", storageURL: storage)
    try await rebooted.refresh(accountIDs: [])
    await rebooted.waitForCollection()
    let restored = await rebooted.snapshot()
    #expect(restored.accounts.map(\.id) == [accounts[1].id, accounts[2].id, accounts[0].id])
    #expect(restored.accounts.first?.pinned == true)
    #expect(restored.accounts.last?.identityColorIndex == 5)
    #expect(await rebooted.warmupStatuses()[accounts[0].id]?.enabled == true)
    #expect(await rebooted.warmupStatuses()[accounts[0].id]?.model == "opencode-go/cheap")
    #expect(restored.status.inventory.data?.namespaceId == namespace["id"] as? String)
    #expect(AccountIdentityStore(url: storage).state.namespaces.count == 2)
    #expect(try OpenCodeInventory(path: database.path).databaseIdentity() == stable)
    #expect(await rebooted.activityResponse().activity.error == nil)
    #expect(await rebooted.activityResponse().activity.data?.source.namespaceId == namespace["id"] as? String)
    if deviceOffset == 0 {
        let replacement = directory.appendingPathComponent("replacement.db")
        try FileManager.default.copyItem(at: database, to: replacement)
        let independent = TallyOwner(databasePath: replacement.path, appBuild: "replacement", storageURL: storage)
        try await independent.refresh(accountIDs: [])
        await independent.waitForCollection()
        let separate = await independent.snapshot()
        #expect(Set(separate.accounts.map(\.id)).isDisjoint(with: accounts.map(\.id)))
        #expect(separate.accounts.allSatisfy { $0.pinned })
        #expect(separate.accounts.first?.identityColorIndex == 0)
        #expect(await independent.warmupStatuses().isEmpty)
    }
}

@Test func filesystemNamespaceAndSchemaFailuresAreIndependent() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("opencode.db").path
    func create(_ path: String) throws {
        var db: OpaquePointer?
        #expect(sqlite3_open(path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        #expect(sqlite3_exec(db, "CREATE TABLE credential (id TEXT, label TEXT, value TEXT, integration_id TEXT, time_created INTEGER, active INTEGER); INSERT INTO credential VALUES ('same-row', 'Same', '{\"type\":\"key\",\"key\":\"same-key\"}', 'opencode-go', 1, 1); CREATE TABLE message (incompatible TEXT);", nil, nil, nil) == SQLITE_OK)
    }
    try create(path)
    let owner = TallyOwner(databasePath: path, appBuild: "test", storageURL: directory.appendingPathComponent("state.json"))
    try await owner.refresh(accountIDs: [])
    let first = await owner.snapshot()
    #expect(first.accounts.count == 1)
    let alias = directory.appendingPathComponent("alias.db").path
    try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: path)
    try await owner.setDatabasePath(alias)
    #expect(await owner.snapshot().accounts.first?.id == first.accounts.first?.id)
    let old = path + ".old"
    try FileManager.default.moveItem(atPath: path, toPath: old)
    try create(path)
    try await owner.refresh(accountIDs: [])
    #expect(await owner.snapshot().status.inventory.data?.namespaceId != first.status.inventory.data?.namespaceId)
    #expect(await owner.snapshot().accounts.first?.id != first.accounts.first?.id)
    try await owner.setDatabasePath(old)
    #expect(await owner.snapshot().accounts.first?.id == first.accounts.first?.id)
    await owner.waitForCollection()
    var db: OpaquePointer?
    #expect(sqlite3_open(old, &db) == SQLITE_OK)
    #expect(sqlite3_exec(db, "ALTER TABLE credential RENAME COLUMN value TO incompatible", nil, nil, nil) == SQLITE_OK)
    sqlite3_close(db)
    await #expect(throws: Fault.self) { try await owner.refresh(accountIDs: []) }
    #expect(await owner.snapshot().accounts.first?.id == first.accounts.first?.id)
    #expect(await owner.snapshot().status.inventory.error?.code == "inventory_schema_incompatible")
    await #expect(throws: Error.self) { try await owner.setDatabasePath(path + ".missing") }
    #expect(await owner.snapshot().accounts.isEmpty)
    #expect(await owner.snapshot().status.inventory.data == nil)
}

@Test func duplicateNamesAndProviderLocalPaletteHaveStableOrder() async throws {
    let entries = providerOrder.flatMap { provider in
        (0..<7).map { index in
            StoredCredential(storedID: "\(provider)-\(index)", name: index == 0 ? "Alpha" : "alpha", key: "\(provider)-secret-\(index)", provider: provider)
        }
    }
    let scenario = InventoryScenario()
    scenario.set(entries.reversed())
    let owner = TallyOwner(clock: { Date() }, inventory: { try scenario.read() }, collect: { _ in throw Fault("unexpected", "No collection expected.") })
    try await owner.refresh(accountIDs: [])
    let first = await owner.snapshot()
    #expect(first.accounts.map(\.provider) == providerOrder.flatMap { Array(repeating: $0, count: 7) })
    for provider in providerOrder {
        let accounts = first.accounts.filter { $0.provider == provider }
        #expect(accounts.map(\.identityColorIndex) == [0, 1, 2, 3, 4, 5, 0])
        #expect(accounts.map(\.name) == ["Alpha"] + Array(repeating: "alpha", count: 6))
    }
    scenario.set(entries)
    try await owner.refresh(accountIDs: [])
    #expect(await owner.snapshot().accounts.map(\.id) == first.accounts.map(\.id))
}

@Test func competingOwnersCannotOverwriteSavedPreferences() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let storage = directory.appendingPathComponent("accounts.json")
    let scenario = InventoryScenario()
    scenario.set([StoredCredential(storedID: "a", name: "A", key: "synthetic")])
    let first = TallyOwner(clock: { Date() }, storageURL: storage, inventory: { try scenario.read() }, collect: { _ in throw Fault("unexpected", "No provider requests expected.") })
    try await first.refresh(accountIDs: [])
    let accountID = try #require(await first.snapshot().accounts.first?.id)
    let second = TallyOwner(clock: { Date() }, storageURL: storage, inventory: { try scenario.read() }, collect: { _ in throw Fault("unexpected", "No provider requests expected.") })
    try await first.setIdentityColor(accountID: accountID, index: 5)
    try await first.setPins([])
    try await first.setWarmup(accountID: accountID, enabled: true, model: "opencode-go/cheap")
    let saved = try Data(contentsOf: storage)
    try await second.refresh(accountIDs: [])
    #expect(await second.settingsError()?.code == "settings_storage_unavailable")
    #expect(try Data(contentsOf: storage) == saved)
    await #expect(throws: Fault.self) { try await second.setIdentityColor(accountID: accountID, index: 2) }
    await second.shutdown()
    #expect(try Data(contentsOf: storage) == saved)
    try await first.setIdentityColor(accountID: accountID, index: 4)
    #expect(await first.settingsError() == nil)
}

@Test func preferenceWriteFailureDoesNotStopCollectionOrClaimSavedPins() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("not-a-directory")
    try Data("blocking file".utf8).write(to: file)
    let owner = TallyOwner(clock: { Date() }, storageURL: file.appendingPathComponent("state.json"), inventory: {
        InventoryRead(databaseIdentity: "db", credentials: [StoredCredential(storedID: "row", name: "Go", key: "secret")])
    }, collect: { _ in try GoUsage.decode(fixture("go-valid")) })
    try await owner.refresh()
    await owner.waitForCollection()
    #expect(await owner.snapshot().accounts.first?.groups.quotas.data != nil)
    #expect(await owner.settingsError()?.code == "settings_storage_unavailable")
    await #expect(throws: Fault.self) { try await owner.setPins([]) }
    #expect(await owner.snapshot().accounts.first?.pinned == true)
    let account = try #require(await owner.snapshot().accounts.first)
    await #expect(throws: Fault.self) { try await owner.setIdentityColor(accountID: account.id, index: 3) }
    #expect(await owner.snapshot().accounts.first?.identityColorIndex == account.identityColorIndex)
    try FileManager.default.removeItem(at: file)
    try await owner.refresh(accountIDs: [])
    #expect(await owner.settingsError() == nil)
}

@Test func inventoryRescanPreservesInFlightReadingState() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("opencode.db").path
    var db: OpaquePointer?
    #expect(sqlite3_open(path, &db) == SQLITE_OK)
    #expect(sqlite3_exec(db, "CREATE TABLE credential (id TEXT, label TEXT, value TEXT, integration_id TEXT, time_created INTEGER, active INTEGER); INSERT INTO credential VALUES ('row', 'Go', '{\"type\":\"key\",\"key\":\"secret\"}', 'opencode-go', 1, 1);", nil, nil, nil) == SQLITE_OK)
    sqlite3_close(db)
    let source = OpenCodeInventory(path: path)
    let (observations, continuation) = AsyncStream<GoObservation>.makeStream()
    let owner = TallyOwner(clock: { Date() }, inventory: {
        try source.read()
    }, collect: { _ in
        for await observation in observations { return observation }
        throw Fault("unexpected", "Missing synthetic observation.")
    })
    try await owner.refresh()
    let first = await owner.snapshot().accounts[0].groups.quotas
    #expect(first.refreshing)
    try await owner.setDatabasePath(path)
    #expect(try await owner.refresh().accounts[0].schedule.state == "joined")
    let joined = await owner.snapshot().accounts[0].groups.quotas
    #expect(joined.refreshing)
    #expect(joined.lastAttemptAt == first.lastAttemptAt)
    continuation.yield(try GoUsage.decode(fixture("go-valid")))
    continuation.finish()
    await owner.waitForCollection()
    #expect(await owner.snapshot().accounts[0].groups.quotas.data != nil)
    let alias = directory.appendingPathComponent("alias.db").path
    try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: path)
    try await owner.setDatabasePath(alias)
    #expect(await owner.snapshot().accounts[0].groups.quotas.stale == false)
}

private final class SchedulingScenario: @unchecked Sendable {
    private let lock = NSLock()
    private var time = Date(timeIntervalSince1970: 1_900_000_000)
    private var counts: [String: Int] = [:]
    private var failures: [String: Fault] = [:]
    private var entries = [StoredCredential(storedID: "a", name: "A", key: "a"), StoredCredential(storedID: "b", name: "B", key: "b")]
    func now() -> Date { lock.withLock { time } }
    func advance(_ seconds: TimeInterval) { lock.withLock { time += seconds } }
    func count(_ key: String) -> Int { lock.withLock { counts[key, default: 0] } }
    func fail(_ key: String, _ fault: Fault?) { lock.withLock { failures[key] = fault } }
    func set(_ entries: [StoredCredential]) { lock.withLock { self.entries = entries } }
    func inventory() -> InventoryRead {
        lock.withLock { counts["inventory", default: 0] += 1; return InventoryRead(databaseIdentity: "db", credentials: entries) }
    }
    func call(_ key: String) throws {
        try lock.withLock { counts[key, default: 0] += 1; if let fault = failures[key] { throw fault } }
    }
    func owner(storage: URL? = nil, accountAReset: Date? = nil) -> TallyOwner {
        TallyOwner(clock: { self.now() }, storageURL: storage, inventory: { self.inventory() }, scanActivity: { _ in try self.call("activity"); return ActivityScan(databaseIdentity: "db", rows: []) }, collect: { key in
            try self.call(key)
            let reset = (key == "a" ? accountAReset : nil) ?? self.now().addingTimeInterval(9_000)
            return GoObservation(windows: [QuotaWindow(id: "rolling", label: "5-hour", cadence: "rolling", durationSeconds: 18_000,
                                                       durationSource: "verified_mapping", usedPercent: 20, resetAt: reset)])
        })
    }
}

@Test func manualRefreshBypassesBackoffRetryAfterAndAttemptFloor() async throws {
    let scenario = SchedulingScenario()
    let owner = scenario.owner()
    await owner.wake(); await owner.waitForCollection()
    let accountID = await owner.snapshot().accounts[0].id
    let observed = scenario.now()
    var failure = Fault("provider_unavailable", "Synthetic network failure.")
    failure.retryAt = observed.addingTimeInterval(3_600)
    scenario.fail("a", failure)
    scenario.advance(120)
    await owner.tick(); await owner.waitForCollection()
    #expect(await owner.snapshot().accounts[0].pin.warning)
    let attempts = scenario.count("a")
    await owner.wake(); await owner.waitForCollection()
    #expect(scenario.count("a") == attempts)
    #expect(try await owner.refresh(accountIDs: [accountID]).accounts[0].schedule.state == "started")
    await owner.waitForCollection()
    #expect(scenario.count("a") == attempts + 1)
    #expect(await owner.snapshot().accounts[0].groups.quotas.observedAt == observed)
    scenario.fail("a", nil)
    #expect(try await owner.refresh(accountIDs: [accountID]).accounts[0].schedule.state == "started")
    await owner.waitForCollection()
    #expect(scenario.count("a") == attempts + 2)
    let recovered = await owner.snapshot().accounts[0]
    #expect(!recovered.pin.warning)
    #expect(recovered.groups.quotas.error == nil)
    #expect(recovered.groups.quotas.nextAttemptAt == scenario.now().addingTimeInterval(120))
    await owner.shutdown()
}

@Test @MainActor func quotaWarningExplainsFailuresAgeResetAndRecovery() throws {
    let now = Date(timeIntervalSince1970: 1_900_000_000)
    var account = Account(id: "warning", name: "Fixture")
    account.groups.quotas.fail(Fault.connection(URLError(.notConnectedToInternet), provider: "Anthropic"), at: now)
    let unavailable = try #require(QuotaWarning.message(for: account, now: now))
    #expect(unavailable.contains("This Mac is offline"))
    #expect(unavailable.contains("No successful quota reading yet"))
    var window = QuotaWindow(id: "session", label: "5-hour", cadence: "rolling", durationSeconds: 18_000,
                             durationSource: "provider", usedPercent: 20, resetAt: now.addingTimeInterval(3_600))
    window.derive(at: now, groupStale: false)
    account.groups.quotas.succeed(Quotas(windows: [window]), at: now)
    #expect(QuotaWarning.message(for: account, now: now) == nil)
    account.groups.quotas.age(at: now.addingTimeInterval(300))
    account.groups.quotas.nextAttemptAt = now.addingTimeInterval(480)
    let aged = try #require(QuotaWarning.message(for: account, now: now.addingTimeInterval(300)))
    #expect(aged.contains("Last successful quota reading"))
    #expect(aged.contains("Showing saved percentages"))
    #expect(aged.contains("Next automatic attempt"))
    #expect(aged.contains("Click Refresh to retry now"))
    account.groups.quotas.refreshing = true
    let refreshing = try #require(QuotaWarning.message(for: account, now: now))
    #expect(refreshing.contains("Retrying now"))
    #expect(!refreshing.contains("Next automatic attempt"))
    window.derive(at: now.addingTimeInterval(3_600), groupStale: false)
    account.groups.quotas.succeed(Quotas(windows: [window]), at: now.addingTimeInterval(3_600))
    #expect(QuotaWarning.message(for: account, now: now)?.contains("5-hour: reset time passed") == true)
}

@Test func connectionFailuresKeepUsefulReasonsWithoutRequestDetails() {
    for (code, expected) in [(URLError.timedOut, "timed out"), (.networkConnectionLost, "connection was lost"),
                             (.cannotFindHost, "DNS"), (.serverCertificateUntrusted, "secure connection failed")] {
        let error = URLError(code, userInfo: [NSLocalizedDescriptionKey: "private-token", NSURLErrorFailingURLErrorKey: URL(string: "https://example.test/private-token")!])
        let fault = Fault.connection(error, provider: "Fixture")
        #expect(fault.code == "provider_unavailable")
        #expect(fault.message.contains(expected))
        #expect(!fault.message.contains("private-token"))
    }
    #expect(!Fault.connection(NSError(domain: "private-token", code: 1), provider: "Fixture").message.contains("private-token"))
}

@Test(arguments: [30, 90]) func quotaResetAdvancesOnlyTheAffectedCollection(resetAfter: Int) async {
    let scenario = SchedulingScenario()
    let start = scenario.now()
    let owner = scenario.owner(accountAReset: start.addingTimeInterval(Double(resetAfter)))
    await owner.tick(); await owner.waitForCollection()
    let delay = Double(max(resetAfter, 60))
    #expect(await owner.snapshot().accounts[0].groups.quotas.nextAttemptAt == start.addingTimeInterval(delay))
    scenario.advance(delay - 1)
    await owner.tick(); await owner.waitForCollection()
    #expect(scenario.count("a") == 1)
    scenario.advance(1)
    await owner.tick(); await owner.waitForCollection()
    #expect(scenario.count("a") == 2 && scenario.count("b") == 1 && scenario.count("activity") == 1)
    // The provider repeated the same reset; resume normal polling.
    #expect(await owner.snapshot().accounts[0].groups.quotas.nextAttemptAt == scenario.now().addingTimeInterval(120))
}

@Test func controlledCadenceWakeMinimumAndRefreshValidation() async throws {
    let scenario = SchedulingScenario()
    let owner = scenario.owner()
    await owner.tick(); await owner.waitForCollection()
    let initial = await owner.snapshot()
    #expect(scenario.count("a") == 1 && scenario.count("b") == 1 && scenario.count("activity") == 1)
    #expect(initial.accounts[0].groups.quotas.nextAttemptAt == scenario.now().addingTimeInterval(120))
    scenario.advance(119)
    await owner.tick(); await owner.waitForCollection()
    #expect(scenario.count("a") == 1 && scenario.count("inventory") == 1)
    scenario.advance(1)
    await owner.tick(); await owner.waitForCollection()
    #expect(scenario.count("a") == 2 && scenario.count("inventory") == 2)
    let id = initial.accounts[0].id
    let scans = scenario.count("activity")
    await #expect(throws: Fault.self) { try await owner.refresh(accountIDs: [id, "unknown"]) }
    #expect(scenario.count("activity") == scans)
    #expect(try await owner.refresh(accountIDs: []).accounts.isEmpty)
    await owner.waitForCollection()
    #expect(scenario.count("activity") == scans + 1 && scenario.count("a") == 2)
    scenario.advance(59)
    await owner.wake()
    await owner.waitForCollection()
    #expect(scenario.count("a") == 2)
    scenario.advance(1)
    #expect(try await owner.refresh(accountIDs: [id]).accounts[0].schedule.state == "started")
    await owner.waitForCollection()
    scenario.advance(60)
    await owner.wake(); await owner.waitForCollection()
    #expect(scenario.count("a") == 4 && scenario.count("b") == 3)
    #expect(await owner.snapshot().accounts[0].groups.quotas.observedAt == scenario.now())
    let duplicate = try await owner.refresh(accountIDs: [id, id])
    #expect(duplicate.accounts.count == 1 && duplicate.accounts[0].schedule.state == "started")
    await owner.waitForCollection()
    #expect(scenario.count("a") == 5)
}

@Test func backoffRetryAfterAndRestartRetainIndependentLastGoodReadings() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let scenario = SchedulingScenario()
    let storage = directory.appendingPathComponent("readings.json")
    let owner = scenario.owner(storage: storage)
    try await owner.refresh(); await owner.waitForCollection()
    let observed = scenario.now()
    scenario.fail("a", Fault("provider_unavailable", "Synthetic failure."))
    scenario.advance(60)
    for delay: TimeInterval in [120, 240, 480, 900, 900] {
        let response = try await owner.refresh()
        #expect(response.accounts[0].schedule.state == "started")
        await owner.waitForCollection()
        let snapshot = await owner.snapshot()
        #expect(snapshot.accounts[0].groups.quotas.observedAt == observed)
        #expect(snapshot.accounts[0].groups.quotas.data?.windows[0].usedPercent == 20)
        #expect(snapshot.accounts[0].groups.quotas.nextAttemptAt == scenario.now().addingTimeInterval(delay))
        #expect(snapshot.accounts[0].groups.quotas.error?.retryAt == scenario.now().addingTimeInterval(delay))
        #expect(!snapshot.accounts[1].groups.quotas.stale)
        let activityCalls = scenario.count("activity")
        let calls = scenario.count("a")
        await owner.wake()
        await owner.waitForCollection()
        #expect(scenario.count("a") == calls)
        #expect(scenario.count("activity") == activityCalls + 1)
        scenario.advance(delay)
    }
    var longer = Fault("provider_unavailable", "Rate limited.")
    longer.retryAt = scenario.now().addingTimeInterval(3_600)
    scenario.fail("a", longer)
    try await owner.refresh(); await owner.waitForCollection()
    let restarted = scenario.owner(storage: storage)
    await restarted.wake(); await restarted.waitForCollection()
    #expect(await restarted.snapshot().accounts[0].groups.quotas.nextAttemptAt == longer.retryAt)
    #expect(await restarted.snapshot().accounts[0].groups.quotas.stale)
    #expect(await restarted.snapshot().accounts[0].groups.quotas.observedAt == observed)
    let calls = scenario.count("a")
    scenario.advance(900)
    await restarted.wake(); await restarted.waitForCollection()
    #expect(scenario.count("a") == calls)
    scenario.fail("a", nil); scenario.advance(2_700)
    await restarted.tick(); await restarted.waitForCollection()
    #expect(scenario.count("a") == calls + 1)
    #expect(await restarted.snapshot().accounts[0].groups.quotas.nextAttemptAt == scenario.now().addingTimeInterval(120))
    #expect(!String(decoding: try Data(contentsOf: storage), as: UTF8.self).contains("\"key\""))
}

@Test func tokenRotationPreservesFreshReadingsAndCancelsRefresh() async throws {
    let scenario = SchedulingScenario()
    var credential = StoredCredential(storedID: "a", name: "A", key: "old", provider: "anthropic", refresh: "continuity")
    scenario.set([credential])
    let (values, continuation) = AsyncStream<GoObservation>.makeStream()
    defer { continuation.finish() }
    let owner = TallyOwner(clock: { scenario.now() }, inventory: { scenario.inventory() }, collections: { _ in
        [.go {
            for await value in values { return value }
            throw Fault("cancelled", "Synthetic collection cancelled.")
        }]
    }, collect: { _ in throw Fault("unexpected", "Uses synthetic jobs.") })
    try await owner.refresh()
    continuation.yield(GoObservation(windows: []))
    await owner.waitForCollection()
    let first = await owner.snapshot().accounts[0]
    scenario.advance(60)
    try await owner.refresh()
    #expect(await owner.snapshot().accounts[0].groups.quotas.refreshing)
    credential.key = "rotated"
    scenario.set([credential])
    await owner.wake()
    let rotated = await owner.snapshot().accounts[0]
    #expect(rotated.id == first.id)
    #expect(!rotated.groups.plan.stale && !rotated.groups.plan.refreshing)
    #expect(!rotated.groups.quotas.stale && !rotated.groups.quotas.refreshing)
    #expect(!rotated.groups.extraUsage.stale && !rotated.groups.extraUsage.refreshing)
    #expect(!rotated.groups.balances.stale && !rotated.groups.balances.refreshing)
    #expect(!rotated.groups.resetSummary.stale && !rotated.groups.resetSummary.refreshing)
    #expect(!rotated.groups.resetDetails.stale && !rotated.groups.resetDetails.refreshing)
    #expect(rotated.groups.quotas.observedAt == first.groups.quotas.observedAt)
    #expect(rotated.groups.quotas.data?.windows.isEmpty == true)
    #expect(rotated.groups.quotas.error == nil)
    await owner.shutdown()
}

@Test func rejectedAndExpiredCredentialsRequireChangedUsableTokens() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let scenario = SchedulingScenario()
    var credential = StoredCredential(storedID: "a", name: "A", key: "old", refresh: "continuity", expiresAt: scenario.now().addingTimeInterval(60))
    scenario.set([credential])
    scenario.fail("old", Fault("credentials_rejected", "Rejected."))
    let owner = scenario.owner(storage: directory.appendingPathComponent("state.json"))
    try await owner.refresh(); await owner.waitForCollection()
    let id = try #require(await owner.snapshot().accounts.first?.id)
    scenario.advance(60)
    #expect(try await owner.refresh().accounts[0].schedule.state == "blocked")
    let restarted = scenario.owner(storage: directory.appendingPathComponent("state.json"))
    #expect(try await restarted.refresh().accounts[0].schedule.state == "blocked")
    #expect(scenario.count("old") == 1)
    credential.key = "new-expired"; credential.expiresAt = scenario.now()
    scenario.set([credential])
    #expect(try await restarted.refresh().accounts[0].schedule.reason?.code == "credentials_expired")
    #expect(scenario.count("new-expired") == 0)
    credential.expiresAt = scenario.now().addingTimeInterval(600)
    scenario.set([credential])
    #expect(try await restarted.refresh().accounts[0].schedule.state == "blocked")
    credential.key = "usable"
    scenario.set([credential])
    #expect(try await restarted.refresh().accounts[0].schedule.state == "started")
    await restarted.waitForCollection()
    #expect(await restarted.snapshot().accounts[0].id == id)
    #expect(scenario.count("usable") == 1)
}

@Test func independentGroupsKeepSuccessAbsenceAttemptAndFailureSeparate() async throws {
    let scenario = SchedulingScenario()
    let (values, continuation) = AsyncStream<[GroupObservation]>.makeStream()
    let owner = TallyOwner(clock: { scenario.now() }, inventory: { scenario.inventory() }, collections: { _ in
        [CollectionJob(id: "plan", groups: [.plan]) {
            for await value in values { return value }
            throw Fault("provider_unavailable", "Optional metadata failed.")
        }, CollectionJob(id: "usage", groups: [.quotas]) {
            [.quotas(Quotas(windows: []))]
        }]
    }, collect: { _ in throw Fault("unexpected", "Uses independent jobs.") })
    scenario.set([StoredCredential(storedID: "a", name: "A", key: "a")])
    try await owner.refresh()
    let started = scenario.now()
    #expect(try await owner.refresh().accounts[0].schedule.state == "joined")
    scenario.advance(30)
    continuation.yield([.plan(Plan(name: "Example"))])
    await owner.waitForCollection()
    var groups = await owner.snapshot().accounts[0].groups
    #expect(groups.plan.lastAttemptAt == started)
    #expect(groups.plan.observedAt == scenario.now())
    #expect(groups.quotas.data?.windows.isEmpty == true)
    scenario.advance(60)
    try await owner.refresh()
    continuation.yield([.plan(nil)])
    await owner.waitForCollection()
    groups = await owner.snapshot().accounts[0].groups
    #expect(groups.plan.data == nil && groups.plan.observedAt == scenario.now() && groups.plan.error == nil)
    let lastGood = groups.plan.observedAt
    continuation.finish()
    scenario.advance(60)
    try await owner.refresh(); await owner.waitForCollection()
    groups = await owner.snapshot().accounts[0].groups
    #expect(groups.plan.stale && groups.plan.observedAt == lastGood)
    #expect(!groups.quotas.stale && groups.quotas.observedAt == scenario.now())
    scenario.advance(60)
    #expect(try await owner.refresh().accounts[0].schedule.state == "started")
    await owner.waitForCollection()
    groups = await owner.snapshot().accounts[0].groups
    #expect(groups.plan.observedAt == lastGood && !groups.quotas.stale)
}

@Test func corruptedCacheStillCollectsAndAgeDoesNotChangeObservations() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let storage = directory.appendingPathComponent("state.json")
    try Data("{damaged".utf8).write(to: storage)
    let scenario = SchedulingScenario()
    let owner = scenario.owner(storage: storage)
    try await owner.refresh(); await owner.waitForCollection()
    let first = await owner.snapshot()
    #expect(await owner.settingsError()?.code == "settings_storage_unavailable")
    #expect(try String(contentsOf: storage, encoding: .utf8) == "{damaged")
    await #expect(throws: Fault.self) { try await owner.setIdentityColor(accountID: first.accounts[0].id, index: 5) }
    #expect(try String(contentsOf: storage, encoding: .utf8) == "{damaged")
    scenario.advance(299)
    #expect(await owner.snapshot().accounts[0].groups.quotas.stale == false)
    scenario.advance(1)
    let aged = await owner.snapshot()
    #expect(aged.accounts[0].groups.quotas.stale)
    #expect(aged.accounts[0].groups.quotas.observedAt == first.accounts[0].groups.quotas.observedAt)
    #expect(aged.accounts[0].groups.quotas.data?.windows[0].pacing == nil)
    #expect(scenario.count("a") == 1)
    // Explicitly replace the damaged fixture before testing duplicate-record recovery.
    var cache = AccountIdentityStore(url: nil)
    cache.state.namespaces["db"] = InventoryNamespace(records: first.accounts.map {
        IdentityRecord(evidence: StoredCredential(storedID: $0.name.lowercased(), name: $0.name, key: $0.name.lowercased()).evidence, account: $0, present: true)
    })
    try Wire.encoder().encode(cache.state).write(to: storage, options: .atomic)
    cache = AccountIdentityStore(url: storage)
    let duplicate = try #require(cache.state.namespaces["db"]?.records.first)
    cache.state.namespaces["db"]?.records.append(duplicate)
    try cache.save()
    let restarted = scenario.owner(storage: storage)
    try await restarted.refresh(); await restarted.waitForCollection()
    let recovered = await restarted.snapshot()
    #expect(recovered.accounts.map(\.id) == first.accounts.map(\.id))
    #expect(recovered.accounts.allSatisfy { !$0.groups.quotas.stale })
    #expect(scenario.count("a") == 2)
}

@Test func strandedIdentityRecordsArePrunedToTheNewest() throws {
    func record(_ name: String, present: Bool) -> IdentityRecord {
        IdentityRecord(evidence: StoredCredential(storedID: "row", name: "Max", key: name).evidence,
                       account: Account(id: name, name: "Max"),
                       present: present)
    }
    let limit = InventoryNamespace.retainedAbsentRecords
    var records = (0..<limit + 5).map { record("rotated-\($0)", present: false) }
    records.insert(record("current", present: true), at: 3)
    let storage = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
    defer { try? FileManager.default.removeItem(at: storage) }
    try Wire.encoder().encode(AccountIdentityStore.State(namespaces: ["db": InventoryNamespace(records: records)])).write(to: storage)
    let ids = try #require(AccountIdentityStore(url: storage).state.namespaces["db"]).records.map(\.account.id)
    #expect(ids == ["current"] + (5..<limit + 5).map { "rotated-\($0)" })
}

@Test @MainActor func confirmedWeeklyLimitSelectsAccountNotice() throws {
    let now = Date(timeIntervalSince1970: 1_900_000_000)
    var session = QuotaWindow(id: "session", label: "5-hour", cadence: "rolling", durationSeconds: 18_000,
                              durationSource: "provider", usedPercent: 82, resetAt: now.addingTimeInterval(10_000))
    session.derive(at: now, groupStale: false)
    var weekly = QuotaWindow(id: "weekly_all", label: "Weekly", cadence: "weekly", durationSeconds: 604_800,
                             durationSource: "provider", usedPercent: 100, resetAt: now.addingTimeInterval(400_000))
    weekly.derive(at: now, groupStale: false)
    var fable = weekly
    fable.id = "fable"; fable.label = "Fable"; fable.scope = "model"; fable.usedPercent = 0
    fable.derive(at: now, groupStale: false)
    var account = Account(id: "test", name: "Test")
    account.groups.quotas.succeed(Quotas(windows: [session, weekly, fable]), at: now)
    let limit = try #require(account.confirmedWeeklyLimit(at: now))
    #expect(limit.id == weekly.id)
    #expect(limit.resetAt == weekly.resetAt)
    #expect(QuotaRow(window: session, now: now).limitDate != nil)
    #expect(account.confirmedWeeklyLimit(at: now.addingTimeInterval(300)) == nil)
    account.groups.quotas.stale = true
    #expect(account.confirmedWeeklyLimit(at: now) == nil)
    account.groups.quotas.stale = false
    account.groups.quotas.error = Fault("provider_unavailable", "Unavailable")
    #expect(account.confirmedWeeklyLimit(at: now) == nil)
    account.groups.quotas.error = nil
    for changed in [
        { (window: inout QuotaWindow) in window.usedPercent = 99.9 },
        { (window: inout QuotaWindow) in window.usedPercent = nil },
        { (window: inout QuotaWindow) in window.scope = "model" },
        { (window: inout QuotaWindow) in window.cadence = "rolling" },
        { (window: inout QuotaWindow) in window.stale = true },
        { (window: inout QuotaWindow) in window.resetAt = now }
    ] {
        var candidate = weekly
        changed(&candidate)
        account.groups.quotas.data = Quotas(windows: [session, candidate, fable])
        #expect(account.confirmedWeeklyLimit(at: now) == nil)
    }
    weekly.resetAt = nil
    account.groups.quotas.data = Quotas(windows: [weekly])
    #expect(account.confirmedWeeklyLimit(at: now) != nil)
    weekly.usedPercent = 0
    weekly.derive(at: now, groupStale: false)
    account.groups.quotas.data = Quotas(windows: [weekly])
    #expect(account.confirmedWeeklyLimit(at: now) == nil)
}

@Test @MainActor func pacingBoundariesAndRetryAfterParsing() throws {
    let now = Date(timeIntervalSince1970: 1_900_000_000)
    func window(duration: Double?, elapsed: Double, used: Double? = 20) -> QuotaWindow {
        QuotaWindow(id: "quota", label: "Quota", cadence: "other", durationSeconds: duration, durationSource: duration == nil ? "unknown" : "provider",
                    usedPercent: used, resetAt: now.addingTimeInterval((duration ?? 1_000) - elapsed))
    }
    for (duration, minimum) in [(1_000.0, 60.0), (18_000.0, 180.0)] {
        var early = window(duration: duration, elapsed: minimum - 0.001)
        early.derive(at: now, groupStale: false)
        #expect(early.pacing == nil)
        #expect(QuotaRow(window: early, now: now).limitDate == nil)
        var exact = window(duration: duration, elapsed: minimum)
        exact.derive(at: now, groupStale: false)
        #expect(exact.pacing?.projectedUsedPercent == 20 * duration / minimum)
        #expect(exact.pacing!.sparePercent < 0 && exact.pacing!.runOutAt! < exact.resetAt!)
        #expect(QuotaRow(window: exact, now: now).limitDate == exact.pacing?.runOutAt)
    }
    var lasts = window(duration: 1_000, elapsed: 500, used: 10)
    lasts.derive(at: now, groupStale: false)
    #expect(lasts.pacing?.projectedUsedPercent == 20 && lasts.pacing?.sparePercent == 80)
    #expect(lasts.pacing?.runOutAt == nil && lasts.pacing?.runOutReason != nil)
    #expect(QuotaRow(window: lasts, now: now).limitDate == nil)
    for used in [4.0, 5.0] {
        var nearEmpty = window(duration: 18_000, elapsed: 180, used: used)
        nearEmpty.derive(at: now, groupStale: false)
        #expect(nearEmpty.pacing?.runOutAt != nil)
        #expect((QuotaRow(window: nearEmpty, now: now).limitDate != nil) == (used >= 5))
        nearEmpty.derive(at: now, groupStale: true)
        #expect(QuotaRow(window: nearEmpty, now: now).limitDate == nil)
    }
    for var invalid in [window(duration: nil, elapsed: 500), window(duration: 0, elapsed: 0), window(duration: 1_000, elapsed: -1),
                        window(duration: 1_000, elapsed: 1_000), window(duration: 1_000, elapsed: 500, used: 0), window(duration: 1_000, elapsed: 500, used: nil)] {
        invalid.derive(at: now, groupStale: false)
        #expect(invalid.pacing == nil && invalid.pacingUnavailableReason != nil)
        #expect(QuotaRow(window: invalid, now: now).limitDate == nil)
    }
    #expect(GoUsage.retryAfter("3600", at: now) == now.addingTimeInterval(3_600))
    #expect(GoUsage.retryAfter("Wed, 21 Oct 2037 07:28:00 GMT", at: now) != nil)
    #expect(GoUsage.retryAfter("invalid", at: now) == nil)
    #expect(GoUsage.retryAfter("-5", at: now) == nil)
    #expect(GoUsage.retryAfter("inf", at: now) == nil)
}

@Test func activityFailureKeepsItsLastSuccessAndNeverStalesProviderGroups() async throws {
    let scenario = SchedulingScenario()
    let owner = scenario.owner()
    try await owner.refresh(); await owner.waitForCollection()
    let success = await owner.activitySnapshot()
    #expect(success.observedAt == scenario.now() && !success.stale)
    scenario.advance(15)
    scenario.fail("activity", Fault("activity_unavailable", "Synthetic scan failure."))
    try await owner.refresh(); await owner.waitForCollection()
    let failed = await owner.activitySnapshot()
    #expect(failed.stale && failed.observedAt == success.observedAt && failed.lastAttemptAt == scenario.now())
    #expect(await owner.snapshot().accounts.allSatisfy { !$0.groups.quotas.stale })
    let calls = scenario.count("activity")
    scenario.fail("activity", nil)
    #expect(try await owner.refresh(accountIDs: []).activity.state == "started")
    await owner.waitForCollection()
    #expect(scenario.count("activity") == calls + 1)
    scenario.advance(300)
    #expect(await owner.activitySnapshot().stale)
    let unconnected = TallyOwner(clock: { scenario.now() }, inventory: { scenario.inventory() }, collect: { _ in GoObservation(windows: []) })
    try await unconnected.refresh(accountIDs: []); await unconnected.waitForCollection()
    #expect(await unconnected.activitySnapshot().observedAt == nil)
    #expect(await unconnected.activitySnapshot().error?.code == "not_implemented")
}
