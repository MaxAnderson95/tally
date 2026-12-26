import Foundation
import Testing
@testable import TallyClient

/// The rules of web/src/reset.ts, with the same cases as web/test/reset.test.ts.
@MainActor
struct ResetTests {
    private func subscription(_ id: String = "sub", merged: String = "") throws -> Subscription {
        try JSONDecoder.tally.decode(Subscription.self, from: Data("""
        {"id":"\(id)","provider":"openai","kind":"subscription","name":"Personal","identified":true,"plan":null,"usage":null,
        "reading":{"observedAt":null,"nextAttemptAt":null,"stale":false,"error":null},"color":0,"merged":[\(merged)],"warmup":null,"lastReset":null}
        """.utf8))
    }

    nonisolated private static func operation(_ id: String) -> String {
        """
        {"id":"\(id)","machineId":"mac","subscriptionId":"sub","creditId":"credit","state":"confirmed",
        "createdAt":"2026-12-25T10:00:00Z","updatedAt":"2026-12-25T10:00:01Z","acknowledged":false,"error":null}
        """
    }

    nonisolated private static let confirm: StubServer.Answer = { request, exchange in exchange.respond(200, operation(request.body["operationId"]!!)) }

    @Test func repeatsAnUnansweredRequestWithTheSameIDOnTheSameMachineEvenAfterARelaunch() async throws {
        let harness = try Harness { _, exchange in exchange.fail(.networkConnectionLost) }
        defer { harness.cleanUp() }
        let subscription = try subscription()
        await #expect(throws: TallyError.self) { try await harness.tally().useReset("credit", for: subscription, on: "mac") }

        let tally = harness.tally()
        let attempt = try #require(tally.unansweredReset(for: subscription))
        #expect(attempt.machineId == "mac")
        harness.server.answer { _, exchange in exchange.respond(502, "<html>") }
        await #expect(throws: TallyError.self) { try await tally.retryReset(for: subscription) }
        harness.server.answer(with: Self.confirm)
        let operation = try await tally.retryReset(for: subscription)
        #expect(operation.state == .confirmed)
        #expect(tally.unansweredReset(for: subscription) == nil)
        #expect(harness.tally().unansweredReset(for: subscription) == nil)

        let id = attempt.operationId.uuidString.lowercased()
        #expect(harness.server.requests.count == 3)
        for request in harness.server.requests {
            #expect(request.path == "machines/mac/resets")
            #expect(request.body == ["operationId": id, "subscriptionId": "sub", "creditId": "credit"])
        }
    }

    @Test func savesTheIDBeforeTheRequestLeaves() async throws {
        let harness = try Harness()
        defer { harness.cleanUp() }
        let journal = harness.directory.appending(path: "resets.json")
        harness.server.answer { request, exchange in
            let saved = (try? String(contentsOf: journal, encoding: .utf8))?.lowercased() ?? ""
            guard saved.contains(request.body["operationId"]!!) else { return exchange.refuse(500, "not_saved") }
            Self.confirm(request, exchange)
        }
        try await harness.tally().useReset("credit", for: subscription(), on: "mac")
    }

    @Test func sendsNothingWhenTheIDCannotBeSavedOrRead() async throws {
        let harness = try Harness(answer: Self.confirm)
        defer { harness.cleanUp() }
        let journal = harness.directory.appending(path: "resets.json")
        try Data("damaged".utf8).write(to: journal)
        await #expect(throws: TallyError.self) { try await harness.tally().useReset("credit", for: subscription(), on: "mac") }
        try FileManager.default.removeItem(at: journal)

        let tally = harness.tally()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: harness.directory.path())
        await #expect(throws: TallyError.self) { try await tally.useReset("credit", for: subscription(), on: "mac") }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: harness.directory.path())
        #expect(harness.server.requests.isEmpty)
    }

    @Test func aNewResetWaitsForTheUnansweredOne() async throws {
        let harness = try Harness { _, exchange in exchange.fail(.timedOut) }
        defer { harness.cleanUp() }
        let tally = harness.tally()
        await #expect(throws: TallyError.self) { try await tally.useReset("credit", for: subscription("old"), on: "mac") }
        // Someone has marked the subscription as the same account as another one since.
        let merged = try subscription("new", merged: #"{"id":"old","name":""}"#)
        let error = await #expect(throws: TallyError.self) { try await tally.useReset("credit_2", for: merged, on: "mac") }
        #expect(error?.code == .resetUnanswered)
        #expect(harness.server.requests.count == 1)
    }

    @Test(arguments: [(401, "unauthorized"), (409, "reset_blocked"), (503, "machine_offline")])
    func aRefusedFirstRequestEndsTheAttempt(status: Int, code: String) async throws {
        let harness = try Harness { _, exchange in exchange.refuse(status, code) }
        defer { harness.cleanUp() }
        let tally = harness.tally()
        await #expect(throws: TallyError.self) { try await tally.useReset("credit", for: subscription(), on: "mac") }
        #expect(try tally.unansweredReset(for: subscription()) == nil)
    }

    @Test(arguments: [(408, "unexpected"), (502, "machine_no_answer")])
    func anErrorThatProvesNothingKeepsTheAttempt(status: Int, code: String) async throws {
        let harness = try Harness { _, exchange in exchange.refuse(status, code) }
        defer { harness.cleanUp() }
        let tally = harness.tally()
        await #expect(throws: TallyError.self) { try await tally.useReset("credit", for: subscription(), on: "mac") }
        #expect(try tally.unansweredReset(for: subscription()) != nil)
    }

    @Test(arguments: [(401, "unauthorized", true), (403, "forbidden", true), (503, "machine_offline", true), (409, "reset_blocked", false), (404, "not_found", false)])
    func refusingARetryForgetsTheAttemptOnlyWhenItNeverArrived(status: Int, code: String, kept: Bool) async throws {
        let harness = try Harness { _, exchange in exchange.fail(.networkConnectionLost) }
        defer { harness.cleanUp() }
        let tally = harness.tally()
        await #expect(throws: TallyError.self) { try await tally.useReset("credit", for: subscription(), on: "mac") }
        harness.server.answer { _, exchange in exchange.refuse(status, code) }
        await #expect(throws: TallyError.self) { try await tally.retryReset(for: subscription()) }
        #expect(try (tally.unansweredReset(for: subscription()) != nil) == kept)
    }

    @Test func aServerThatDoesNotKnowTheMachineProvesNothing() async throws {
        let harness = try Harness { _, exchange in exchange.fail(.networkConnectionLost) }
        defer { harness.cleanUp() }
        let tally = harness.tally()
        await #expect(throws: TallyError.self) { try await tally.useReset("credit", for: subscription(), on: "mac") }
        harness.server.answer { request, exchange in
            request.path == "refresh" ? exchange.respond(200, state(at: 1, machine: "another")) : exchange.refuse(404, "not_found")
        }
        try await tally.refresh()
        await #expect(throws: TallyError.self) { try await tally.retryReset(for: subscription()) }
        #expect(try tally.unansweredReset(for: subscription()) != nil)
    }
}
