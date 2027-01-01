import Foundation
import Synchronization
import Testing
@testable import TallyClient

@MainActor
struct ConnectionTests {
    @Test func keepsTheLastStateWhenTheStreamDropsAndReconnects() async throws {
        let streams = Mutex<[Held]>([])
        let harness = try Harness { request, exchange in
            if request.path == "session" { return exchange.respond(200, session()) }
            exchange.open()
            let held = Held(exchange: exchange)
            streams.withLock { $0.append(held) }
        }
        defer { harness.cleanUp() }
        let tally = harness.tally()
        tally.start()
        defer { tally.stop() }

        #expect(await eventually { streams.withLock { $0.count } == 1 })
        #expect(tally.connection == .connecting)
        streams.withLock { $0[0].exchange.event(state(at: 1)) }
        #expect(await eventually { tally.connection == .live })
        #expect(tally.state?.pins == ["second-1"])
        #expect(tally.canChange)
        streams.withLock { $0[0].exchange.event(state(at: 2)) }
        #expect(await eventually { tally.state?.pins == ["second-2"] })

        harness.server.answer { _, exchange in exchange.fail(.cannotConnectToHost) }
        streams.withLock { $0[0].exchange.fail(.networkConnectionLost) }
        #expect(await eventually { if case .lost(let error) = tally.connection { error.code == .unreachable } else { false } })
        #expect(tally.state?.pins == ["second-2"])
        #expect(!tally.canChange)

        harness.server.answer { request, exchange in
            if request.path == "session" { return exchange.respond(200, session("read")) }
            exchange.open()
            exchange.event(state(at: 3))
        }
        #expect(await eventually { tally.connection == .live })
        #expect(tally.state?.pins == ["second-3"])
        #expect(tally.access == .read)
        #expect(!tally.canChange)
        #expect(harness.server.requests.allSatisfy { $0.token == "owner-token" })
    }

    @Test func reconnectsWhenTheServerEndsTheStream() async throws {
        let count = Mutex(0)
        let harness = try Harness { request, exchange in
            if request.path == "session" { return exchange.respond(200, session()) }
            let second = count.withLock { $0 += 1; return $0 }
            exchange.open()
            exchange.event(state(at: second))
            if second == 1 { exchange.end() }
        }
        defer { harness.cleanUp() }
        let tally = harness.tally()
        tally.start()
        defer { tally.stop() }
        #expect(await eventually { tally.state?.pins == ["second-2"] && tally.connection == .live })
    }

    @Test func waitsForTheLocalServerToMakeItsToken() async throws {
        let harness = try Harness { request, exchange in
            if request.path == "session" { return exchange.respond(200, session()) }
            exchange.open()
            exchange.event(state(at: 1))
        }
        defer { harness.cleanUp() }
        let token = harness.directory.appending(path: "token")
        try FileManager.default.removeItem(at: token)
        let tally = harness.tally()
        tally.start()
        defer { tally.stop() }
        #expect(await eventually { if case .lost(let error) = tally.connection { error.code == .notStarted } else { false } })
        #expect(harness.server.requests.isEmpty)
        try Data("owner-token".utf8).write(to: token)
        #expect(await eventually { tally.connection == .live })
    }

    @Test func aStrangerOnTheLocalPortIsNotASignOut() async throws {
        let harness = try Harness { _, exchange in exchange.refuse(401, "unauthorized") }
        defer { harness.cleanUp() }
        let tally = harness.tally()
        tally.start()
        defer { tally.stop() }
        #expect(await eventually { harness.server.requests.count > 2 })
        guard case .lost(let error) = tally.connection else { Issue.record("\(tally.connection)"); return }
        #expect(error.message.contains("Another Tally server"))
    }

    @Test func aRevokedRemoteClientIsSignedOutAndStopsAsking() async throws {
        let harness = try Harness()
        defer { harness.cleanUp() }
        let remote = StubServer { _, exchange in exchange.refuse(401, "unauthorized") }
        harness.tokens.setToken("revoked", for: remote.url)
        let tally = harness.tally()
        tally.connect(to: .remote(remote.url))
        defer { tally.stop() }
        #expect(await eventually { tally.connection == .signedOut })
        try await Task.sleep(for: .milliseconds(100))
        #expect(remote.requests.count == 1)
    }

    @Test func pairsWithARemoteServerRemembersItAndSignsOut() async throws {
        let harness = try Harness()
        defer { harness.cleanUp() }
        let remote = StubServer { request, exchange in
            switch (request.method, request.path) {
            case ("POST", "pair"): exchange.respond(200, #"{"clientId":"client_1","token":"new-token","access":"full","machineId":"devbox","machineName":"Devbox"}"#)
            case ("DELETE", "session"): exchange.respond(204, "")
            case (_, "session"): exchange.respond(200, session())
            default:
                exchange.open()
                exchange.event(state(at: 1, machine: "devbox"))
            }
        }
        let tally = harness.tally()
        try await tally.pair(with: .remote(address: " \(remote.url.absoluteString)/ "), code: " ABCD-2345 ", name: "Tally on Mac")
        #expect(await eventually { tally.connection == .live })
        tally.stop()
        #expect(remote.requests[0].token == nil)
        #expect(remote.requests[0].body == ["code": "ABCD-2345", "name": "Tally on Mac"])
        #expect(remote.requests.dropFirst().allSatisfy { $0.token == "new-token" })

        let relaunched = harness.tally()
        #expect(relaunched.server == .remote(remote.url))
        relaunched.start()
        defer { relaunched.stop() }
        #expect(await eventually { relaunched.state?.machineId == "devbox" })
        try await relaunched.signOut()
        #expect(relaunched.server == .local)
        #expect(relaunched.state == nil)
        #expect(harness.tokens.token(for: remote.url) == nil)
        #expect(remote.requests.last?.method == "DELETE")
        #expect(harness.tally().server == .local)
    }

    @Test(arguments: ["devbox.example.com", "ftp://devbox", "https://", "https://me@devbox", "https://devbox/#code=ABCD-2345"])
    func refusesAnAddressThatIsNotAServer(address: String) {
        #expect(throws: TallyError.self) { try Server.remote(address: address) }
    }
}

@MainActor
struct CommandTests {
    @Test func showsTheAnswerAndTheServersMessage() async throws {
        let harness = try Harness { _, exchange in exchange.respond(200, state(at: 5)) }
        defer { harness.cleanUp() }
        let tally = harness.tally()
        try await tally.activate("cred/ä 1", on: "machine_1")
        #expect(tally.state?.pins == ["second-5"])
        #expect(harness.server.requests[0].path == "machines/machine_1/active")
        #expect(harness.server.requests[0].body == ["loginId": "cred/ä 1"])

        harness.server.answer { _, exchange in exchange.refuse(503, "machine_offline", "Devbox is offline.") }
        let refused = await #expect(throws: TallyError.self) { try await tally.unlink("a/b") }
        #expect(refused?.message == "Devbox is offline.")
        #expect(refused?.localizedDescription == "Devbox is offline.")
        #expect(refused?.code == .machineOffline)
        #expect(harness.server.requests.last?.path == "links/a%2Fb")

        harness.server.answer { _, exchange in exchange.respond(502, "<html>Bad gateway</html>") }
        let proxy = await #expect(throws: TallyError.self) { try await tally.refresh() }
        #expect(proxy?.code == .unexpected)
        #expect(proxy?.status == 502)
    }

    @Test func wakesOneMachinesFailoverWithoutSendingSettings() async throws {
        let harness = try Harness { _, exchange in
            #expect(exchange.request.httpBody == nil && exchange.request.httpBodyStream == nil)
            exchange.respond(200, state(at: 5))
        }
        defer { harness.cleanUp() }
        let tally = harness.tally()
        try await tally.wakeFailover(for: .openCodeGo, on: "machine_1")
        let request = try #require(harness.server.requests.first)
        #expect(request.method == "POST")
        #expect(request.path == "machines/machine_1/failover/opencode-go/wake")
        #expect(tally.state?.pins == ["second-5"])
    }

    @Test func namesAMachineAndReadsItsPinnedThreads() async throws {
        let harness = try Harness { _, exchange in exchange.respond(200, state(at: 5)) }
        defer { harness.cleanUp() }
        let tally = harness.tally()
        try await tally.setProfile(name: "Büro", icon: .cloud, of: "machine_1")
        #expect(harness.server.requests[0].path == "machines/machine_1/profile")
        #expect(harness.server.requests[0].body == ["name": "Büro", "icon": "cloud"])

        harness.server.answer { _, exchange in
            exchange.respond(200, #"{"pins":[{"sessionId":"ses_1","loginId":"cred_1","integration":"anthropic","title":"Build","activeAt":"1970-01-01T00:00:05Z","archived":true}]}"#)
        }
        let pin = ThreadPin(sessionId: "ses_1", title: "Build", loginId: "cred_1", activeAt: Date(timeIntervalSince1970: 5), archived: true)
        #expect(try await tally.threadPins(on: "machine_1") == [pin])
        #expect(harness.server.requests[1].path == "machines/machine_1/thread-pins")
    }

    @Test func anOlderAnswerDoesNotReplaceANewerState() async throws {
        let harness = try Harness { _, exchange in exchange.respond(200, state(at: 5)) }
        defer { harness.cleanUp() }
        let tally = harness.tally()
        try await tally.refresh()
        harness.server.answer { _, exchange in exchange.respond(200, state(at: 4)) }
        try await tally.refresh()
        #expect(tally.state?.pins == ["second-5"])
    }
}
