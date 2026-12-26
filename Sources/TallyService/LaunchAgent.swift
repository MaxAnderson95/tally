import Foundation
import TallyClient

/// The launchd agent inside the app's bundle. Its property list, written by scripts/build-app.sh, is the one place that
/// says where the bundled server listens and keeps its state.
struct LaunchAgent: Equatable {
    let plistName: String
    let program: URL
    let server: LocalServer
    let log: URL
}

extension LaunchAgent {
    /// The server's defaults, which apply when the property list does not change them.
    private static let defaultListen = "127.0.0.1:7484"
    private static let defaultState = "~/.local/state/tally"

    /// - Returns: nil when the bundle has no agent, such as in a test or a bare executable.
    init?(bundle: URL) {
        let folder = bundle.appending(path: "Contents/Library/LaunchAgents")
        guard let file = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first(where: { $0.pathExtension == "plist" }),
              let plist = try? PropertyListDecoder().decode(Plist.self, from: Data(contentsOf: file)),
              let url = URL(string: "http://" + (plist.environment["TALLY_LISTEN"] ?? Self.defaultListen)) else { return nil }
        let state = URL(filePath: NSString(string: plist.environment["TALLY_STATE_DIR"] ?? Self.defaultState).expandingTildeInPath)
        plistName = file.lastPathComponent
        program = bundle.appending(path: plist.program)
        server = LocalServer(url: url, stateDirectory: state)
        log = state.appending(path: plist.environment["TALLY_LOG_FILE"] ?? "server.log")
    }

    private struct Plist: Decodable {
        let program: String
        let environment: [String: String]
        private enum CodingKeys: String, CodingKey { case program = "BundleProgram", environment = "EnvironmentVariables" }
    }
}
