import AppKit
import Observation
import TallyClient
import TallyService

/// The app's parts, and the wiring between them that no view should repeat.
@MainActor @Observable
final class AppModel {
    let tally: Tally
    let session: Session
    let service: LocalService
    let updater: Updater
    let loginItem = LoginItem()
    /// This Mac's own choice, not shared with other clients.
    var appearance: Appearance { didSet { UserDefaults.standard.set(appearance.rawValue, forKey: Self.appearanceKey) } }

    @ObservationIgnored private let isReleased: Bool
    private static let appearanceKey = "appearance"

    init() {
        guard let identifier = Bundle.main.bundleIdentifier, let service = LocalService() else {
            fatalError("Run Tally from the app that scripts/build-app.sh builds. It needs the server inside the bundle.")
        }
        self.service = service
        tally = Tally(local: service.server, storage: .app(bundleIdentifier: identifier))
        session = Session(tally: tally)
        // Only the released app has a feed, so a development build never offers to replace itself.
        isReleased = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil
        updater = Updater(startingUpdater: isReleased)
        appearance = UserDefaults.standard.string(forKey: Self.appearanceKey).flatMap(Appearance.init) ?? .system
    }

    func start() {
        if isReleased { loginItem.setUp() }
        tally.start()
        Task { [session] in await session.run() }
        Task { [tally, session] in
            for await state in Observations({ tally.state }) {
                if let state { await session.notifications.receive(state) }
            }
        }
        Task { [tally, service] in
            // A server that stops, starts or is turned off in System Settings shows up as a change of connection.
            for await (_, server) in Observations({ (tally.connection, tally.server) }) where server == .local {
                await service.check()
            }
        }
        Task { [tally, service] in
            // Waiting for the next retry would leave an old error beside a server that runs.
            for await status in Observations({ service.status }) {
                if status == .running, tally.server == .local, case .lost = tally.connection { tally.start() }
            }
        }
        Task { [tally, session] in
            for await _ in NSWorkspace.shared.notificationCenter.notifications(named: NSWorkspace.didWakeNotification).map({ _ in }) {
                session.tick()
                tally.start()
            }
        }
    }
}
