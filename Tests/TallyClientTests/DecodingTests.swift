import Foundation
import Testing
@testable import TallyClient

private func fixture(_ name: String) throws -> String {
    try String(contentsOf: Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures")!, encoding: .utf8)
}

private func decode<T: Decodable>(_ text: String) throws -> T { try JSONDecoder.tally.decode(T.self, from: Data(text.utf8)) }

/// The fixtures are answers from `go run ./cmd/tally-demo`.
@Test func decodesTheStateAServerSends() throws {
    let state: TallyState = try decode(fixture("state"))
    #expect(state.machines.map(\.name) == ["Laptop", "Devbox"])
    #expect(state.machines.map(\.connection) == [.local, .online])

    let devbox = state.machines[1]
    let failover = try #require(devbox.failover.first { $0.integration == .anthropic })
    #expect(failover.settings == FailoverSettings(enabled: true, thresholdPercent: 5, loginIds: ["cred_personal_devbox"]))

    let chatGPT = try #require(state.subscriptions.first { $0.provider == .openAI })
    #expect(state.pins == [chatGPT.id])
    #expect(chatGPT.usage?.resetsAvailable == 2)
    #expect(chatGPT.usage?.windows.first?.remainingPercent == 88)
    #expect(chatGPT.lastReset?.state == .unknown)
    #expect(chatGPT.lastReset?.machineId == devbox.id)

    let warmed = try #require(state.subscriptions.first { $0.warmup != nil })
    #expect(warmed.warmup?.settings == WarmupSettings(enabled: true, model: "claude-haiku-demo", startTime: nil))
    #expect(state.subscriptions.contains { $0.kind == .apiKey && $0.usage == nil })
    #expect(state.subscriptions.contains { $0.reading.error != nil })
}

@Test func decodesActivity() throws {
    let activity: Activity = try decode(fixture("activity"))
    #expect(activity.days.count == 2)
    #expect(activity.days.flatMap(\.entries).contains { $0.tokens.cacheRead > 0 && $0.estimatedCost > 0 })
}

@Test func acceptsValuesAndFieldsFromANewerServer() throws {
    let text = try fixture("state")
        .replacing(#""connection": "online""#, with: #""connection": "sleeping", "battery": {"percent": 40}"#)
        .replacing(#""scope": "account""#, with: #""scope": "team""#)
        .replacing(#""provider": "xai""#, with: #""provider": "newcomer""#)
        .replacing(#""state": "unknown""#, with: #""state": "undone""#)
    let state: TallyState = try decode(text)
    #expect(state.machines[1].connection.rawValue == "sleeping")
    #expect(state.subscriptions.contains { $0.provider.rawValue == "newcomer" })
    #expect(state.subscriptions.contains { $0.usage?.windows.contains { $0.scope.rawValue == "team" } == true })
    #expect(state.subscriptions.contains { $0.lastReset?.state.rawValue == "undone" })
}

@Test func refusesAStateItCannotUnderstand() throws {
    let error = #expect(throws: TallyError.self) {
        let _: TallyState = try decode(#"{"schemaVersion": 2, "fleets": []}"#)
    }
    #expect(error?.code == .unsupportedServer)
}

@Test(arguments: [
    ("2026-12-25T10:00:00Z", 0.0), ("2026-12-25T10:00:00.5Z", 0.5), ("2026-12-25T10:00:00.123456789Z", 0.123456789),
    ("2026-12-25T05:00:00.487625-05:00", 0.487625), ("2026-12-25T05:00:00-05:00", 0),
])
func readsEveryDateGoWrites(text: String, fraction: Double) throws {
    let dates: [Date] = try decode(#"["\#(text)"]"#)
    #expect(abs(dates[0].timeIntervalSince1970 - 1_798_192_800 - fraction) < 0.001)
}

@Test func anIconFromANewerServerIsKept() throws {
    let state: TallyState = try decode(fixture("state").replacingOccurrences(of: #""icon": "server""#, with: #""icon": "hologram""#))
    #expect(state.machines.map(\.icon) == [.laptop, .init(rawValue: "hologram")])
}

@Test func sendsAnyStartTimeAsNull() throws {
    let data = try JSONEncoder().encode(WarmupSettings(enabled: true, model: "m", startTime: nil))
    #expect(String(decoding: data, as: UTF8.self).contains(#""startTime":null"#))
}

@Test func readsServerSentEvents() {
    let text = ": hello\r\nevent: state\r\ndata: {\"a\":\r\ndata:1}\r\n\r\n\n\ndata: plain\n\nevent: cut off\ndata: x"
    var parser = EventParser()
    let events = text.utf8.compactMap { parser.consume($0) }
    #expect(events == [.init(name: "state", data: Data("{\"a\":\n1}".utf8)), .init(name: "message", data: Data("plain".utf8))])
}
