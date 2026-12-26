import Foundation

/// What is true about the background server now, and what to do about it.
struct ServicePlan: Equatable {
    enum Registration: Equatable {
        case none
        case enabled
        /// The user turned Tally off under Login Items in System Settings.
        case denied
    }

    /// The build that launchd was last told about. launchd keeps running an old server, and may refuse to start a new
    /// one, until the changed bundle is registered again.
    struct Build: Codable, Equatable {
        var version: String
        var path: String
    }

    enum Step: Equatable {
        case register
        /// Unregister, which stops the running server, then register the current build.
        case replace
        case unregister
        /// Registered, but nothing listens yet.
        case wait
        case rest(LocalService.Status)
    }

    var wanted: Bool
    var registration: Registration
    var registered: Build?
    var current: Build
    /// The app runs from a disk image or from the temporary copy macOS makes of a downloaded app.
    var temporary: Bool
    var program: URL
    var owner: PortOwner?

    var next: Step {
        guard wanted else { return registration == .none ? .rest(.off) : .unregister }
        if registration == .denied { return .rest(.needsApproval) }
        if temporary { return .rest(.misplaced) }
        if registration == .enabled, registered != current { return .replace }
        if let owner, owner.program?.resolvingSymlinksInPath() != program.resolvingSymlinksInPath() {
            // Not registered: launchd would only restart a server that cannot listen. Registered: it takes over once
            // the port is free.
            return .rest(.portTaken(by: owner.name))
        }
        if registration == .none { return .register }
        return owner == nil ? .wait : .rest(.running)
    }
}

extension PortOwner {
    fileprivate var name: String {
        guard let pid else { return "another user's program" }
        return "\(program?.lastPathComponent ?? "a program") (process \(pid))"
    }
}
