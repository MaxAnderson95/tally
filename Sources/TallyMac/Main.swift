import AppKit
import TallyClient
import TallyService

@main @MainActor
enum Main {
    static func main() {
        let arguments = CommandLine.arguments
        if arguments.count == 3, arguments[1] == "--server" {
            Task {
                print(await controlServer(arguments[2]))
                exit(0)
            }
            dispatchMain()
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }

    /// `Tally --server status|on|off` manages the background server without opening the app, such as before deleting it.
    private static func controlServer(_ command: String) async -> String {
        guard let service = LocalService() else { return "This app has no server inside." }
        switch command {
        case "on": await service.turnOn()
        case "off": await service.turnOff()
        case "status": await service.check()
        default: return "Use --server status, on or off."
        }
        return String(describing: service.status)
    }
}
