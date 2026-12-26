import Foundation
import TallyService

/// The state of this Mac's server in words, with the one thing a person can do about it.
struct ServiceWords: Equatable {
    enum Action: Equatable {
        case turnOn, openLoginItems, tryAgain
        case showLog(URL)
    }

    let title: String
    var detail: String?
    var action: Action?
    var isProblem = true

    /// - Parameter isConnected: Whether the app gets answers from the local address, whoever runs the server there.
    /// - Parameter isOn: Whether the server is meant to run, which says what macOS refused.
    init(_ status: LocalService.Status, isOn: Bool = true, address: URL, isConnected: Bool) {
        switch status {
        case .checking, .starting:
            (title, isProblem) = ("Starting…", false)
        case .running:
            (title, detail, isProblem) = ("Running", "It keeps running after Tally quits and starts again when you log in.", false)
        case .off:
            title = "Off"
            detail = "Usage on this Mac is not read, and failover and warm-ups do not run."
            action = .turnOn
        case .needsApproval:
            title = "Turned off in System Settings"
            detail = "Turn on Tally under Login Items to start the server."
            action = .openLoginItems
        case .portTaken(let program):
            if isConnected {
                (title, isProblem) = ("Started outside this app", false)
                detail = "Tally uses the server that \(program) already runs. It starts its own when that one stops."
            } else {
                title = "Port \(address.port.map(String.init) ?? "") is in use"
                detail = "Quit \(program). Tally then starts its server by itself."
            }
        case .misplaced:
            title = "Move Tally to Applications"
            detail = "macOS cannot keep a server running from this folder. Quit Tally, move it, then open it again."
        case .failing(let log):
            title = "The server keeps stopping"
            detail = "The log says why: \((log.path(percentEncoded: false) as NSString).abbreviatingWithTildeInPath)"
            action = .showLog(log)
        case .refused(let reason):
            title = "macOS did not let Tally \(isOn ? "start" : "stop") its server"
            detail = reason.last?.isPunctuation == true ? reason : reason + "."
            action = .tryAgain
        }
    }
}
