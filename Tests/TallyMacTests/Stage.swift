import AppKit
import Synchronization
import SwiftUI
import Testing
@testable import TallyClient
@testable import TallyMac
@testable import TallyService

/// The answers of `tally-demo`, recorded in Fixtures/demo.json, with changes for one test.
struct Demo {
    typealias Object = [String: Any]
    var json: Object
    /// The threads pinned on each machine. A machine that is missing here gives an answer that cannot be read.
    var threadPins: [Machine.ID: [Object]] = [
        "machine_laptop": [
            pin("ses_1", "Review changes", "cred_side_laptop", "2026-12-25T22:30:00Z"),
            pin("ses_2", "Run tests", "cred_side_laptop", "2026-12-25T23:20:00Z"),
            pin("ses_3", "Archived", "cred_side_laptop", "2026-12-25T23:25:00Z", archived: true),
            pin("ses_old", "", "cred_side_laptop", "2026-12-24T22:30:00Z"),
        ],
        "machine_devbox": [],
    ]

    static func pin(_ session: String, _ title: String, _ login: String, _ activeAt: String, archived: Bool = false) -> Object {
        ["sessionId": session, "title": title, "loginId": login, "activeAt": activeAt, "archived": archived]
    }

    init() throws {
        let file = try #require(Bundle.module.url(forResource: "demo", withExtension: "json", subdirectory: "Fixtures"))
        json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? Object)
    }

    func state() throws -> TallyState { try JSONDecoder.tally.decode(TallyState.self, from: data(of: json["state"]!)) }

    /// Changes everything in a list of the state for which `isMeant` holds.
    mutating func edit(_ list: String, where isMeant: (Object) -> Bool = { _ in true }, _ change: (inout Object) -> Void) {
        var state = json["state"] as! Object
        state[list] = (state[list] as! [Object]).map { item in
            var item = item
            if isMeant(item) { change(&item) }
            return item
        }
        json["state"] = state
    }

    mutating func set(_ key: String, _ value: Any) {
        var state = json["state"] as! Object
        state[key] = value
        json["state"] = state
    }

    mutating func editRule(_ integration: String, on machine: String, _ change: (inout Object) -> Void) {
        edit("machines", where: { $0["id"] as? String == machine }) { machine in
            machine["failover"] = (machine["failover"] as! [Object]).map { rule in
                var rule = rule
                if rule["integration"] as? String == integration { change(&rule) }
                return rule
            }
        }
    }

    mutating func sleepFailover() {
        editRule("anthropic", on: "machine_laptop") { rule in
            rule["enabled"] = true
            rule["loginIds"] = ["cred_side_laptop"]
            rule["sleepingUntil"] = "2026-12-26T01:30:19Z"
        }
    }

    mutating func antigravityAccounts() {
        let state = json["state"] as! Object
        set("machines", Array((state["machines"] as! [Object]).prefix(1)))
        edit("machines") { ($0["logins"], $0["failover"]) = ([], []) }
        func window(_ label: String, _ left: Int, _ seconds: Int) -> Object {
            ["id": label, "label": label, "scope": "model", "overview": true, "durationSeconds": seconds,
             "remainingPercent": left, "resetPassed": false, "resetsAt": seconds == 18000 ? "2026-12-26T01:30:00Z" : "2026-12-28T21:30:00Z"]
        }
        let windows = [window("Gemini 5-hour", 72, 18000), window("Gemini weekly", 85, 604800),
                       window("Claude/GPT 5-hour", 51, 18000), window("Claude/GPT weekly", 8, 604800)]
        let fresh: Object = [
            "id": "research", "provider": "antigravity", "kind": "subscription", "name": "Research", "plan": "Google AI Pro",
            "identified": true, "color": 1, "merged": [], "usage": ["windows": windows],
            "reading": ["observedAt": "2026-12-25T23:30:00Z", "stale": false] as Object,
        ]
        var old = fresh
        (old["id"], old["name"], old["color"], old["plan"]) = ("studio", "Studio", 2, NSNull())
        old["usage"] = ["windows": [window("Gemini weekly", 33, 604800)]]
        old["reading"] = ["observedAt": "2026-12-25T22:15:00Z", "stale": true,
                           "error": ["code": "t3_unavailable", "message": "Could not read cached limits from T3 Code."]] as Object
        set("subscriptions", [fresh, old])
        set("pins", ["research", "studio"])
    }

    /// The recorded answer to a request. Every command answers with the state as it is.
    fileprivate func answer(to path: String) -> Data {
        if path.hasSuffix("/activity") { return data(of: (json["activity"] as! Object)[path.split(separator: "/").dropLast().last.map(String.init)!]!) }
        if path.hasSuffix("/thread-pins") {
            return data(of: threadPins[path.split(separator: "/").dropLast().last.map(String.init)!].map { ["pins": $0] } ?? [:])
        }
        if path.hasSuffix("/pairing-codes") { return Data(#"{"code":"KQ7M-X4TD","expiresAt":"2026-12-25T23:45:00Z"}"#.utf8) }
        let part = ["/clients": "clients", "/reset-credits": "credits", "/models": "models"].first { path.hasSuffix($0.key) }?.value
        return data(of: json[part ?? "state"]!)
    }

    private func data(of object: Any) -> Data { try! JSONSerialization.data(withJSONObject: object) }
}

extension TallyState {
    init(machines: [Machine], subscriptions: [Subscription], pins: [Subscription.ID] = []) {
        self.init(generatedAt: .distantPast, machineId: "mac", machines: machines, subscriptions: subscriptions, pins: pins)
    }
}

/// The app's screens around a server that does not exist, in a window that never appears.
@MainActor
final class Stage {
    let tally: Tally
    let session: Session
    let popover = Navigator(.popover)
    let settings = Navigator(.settings)
    let service: LocalService
    var update: String?
    private let updater = Updater(startingUpdater: false)
    private let defaults: UserDefaults
    private let suite = "tally-mac-tests-\(UUID().uuidString)"
    private var window: NSWindow!
    private(set) var root: NSView!
    private var fitsContent = false

    /// - Parameter live: The address of a running `tally-demo` to use instead of its recorded answers.
    init(_ demo: Demo, live: URL? = nil) throws {
        let suite = suite
        defaults = UserDefaults(suiteName: suite)!
        Answers.demos.withLock { $0[suite] = .init(demo: demo) }
        let directory = URL.temporaryDirectory.appending(path: suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data((live == nil ? suite : "tally-demo-token").utf8).write(to: directory.appending(path: "token"))
        let configuration = URLSessionConfiguration.ephemeral
        if live == nil { configuration.protocolClasses = [Answers.self] }
        tally = Tally(local: LocalServer(url: live ?? URL(string: "http://127.0.0.1:7484")!, stateDirectory: directory),
                      storage: .init(defaults: defaults, tokens: MemoryTokens(), directory: directory), configuration: configuration, retryDelay: { _ in .seconds(60) })
        let state = try demo.state()
        tally.state = state
        tally.connection = .live
        tally.client = Client(id: "owner", name: "Tally on this Mac", access: .full, createdAt: nil, machineId: nil)
        let alerts = AccountNotifications(defaults: defaults, system: .init(request: { true }, denied: { false }, post: { _, _ in }))
        session = Session(tally: tally, notifications: alerts) { live == nil ? state.generatedAt : .now }
        let agent = LaunchAgent(plistName: "test.plist", program: directory, server: LocalServer(url: URL(string: "http://127.0.0.1:7484")!, stateDirectory: directory),
                                log: URL.homeDirectory.appending(path: ".local/state/tally/server.log"))
        service = LocalService(agent: agent, current: .init(version: "1", path: ""), defaults: defaults, system: NoSystem(), pause: .zero)
        service.status = .running
        if live != nil {
            tally.state = nil
            tally.start()
        }
    }

    func cleanUp() {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: URL.temporaryDirectory.appending(path: suite))
    }

    // MARK: Showing

    func showPopover(size: CGSize = Theme.popover, dark: Bool = false) async {
        let view = PopoverView(appearance: .constant(.system), service: service, update: update, actions: .init()).environment(session).environment(popover)
        await show(view, size: size, dark: dark)
    }

    func showSettings(size: CGSize = Theme.settings, dark: Bool = false) async {
        let item = LoginItem(defaults: defaults, system: .init(status: { .enabled }, register: {}, unregister: {}))
        let view = SettingsView(appearance: .constant(.system), service: service, updater: updater, loginItem: item, version: "2.0.0")
            .environment(session).environment(settings)
        await show(view, size: size, dark: dark, styles: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView])
    }

    /// A sheet's content, because a window that never appears shows no sheets.
    func showDialog(_ dialog: Navigator.Dialog, dark: Bool = false) async {
        await show(DialogView(dialog: dialog).asSheet().environment(session).environment(settings).background(Theme.sheet), size: CGSize(width: Theme.sheetWidth, height: 400), dark: dark)
        fitsContent = true
        await settle()
    }

    func show(_ view: some View, size: CGSize, dark: Bool, styles: NSWindow.StyleMask = .borderless) async {
        window = RetinaWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: styles, backing: .buffered, defer: true)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        // SwiftUI builds its accessibility tree only for an assistive app.
        NSApplication.shared.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: true, with: "AXEnhancedUserInterface")
        let content = NSHostingView(rootView: view)
        content.sizingOptions = .intrinsicContentSize
        window.contentView = content
        window.setContentSize(size)
        root = content
        fitsContent = false
        await settle()
    }

    /// Lets tasks, answers and layout finish.
    func settle(_ rounds: Int = 12) async {
        for _ in 0..<rounds {
            spin()
            try? await Task.sleep(for: .milliseconds(15))
        }
    }

    private func spin() {
        root.layoutSubtreeIfNeeded()
        if fitsContent, root.fittingSize.height != root.frame.height { window.setContentSize(CGSize(width: root.frame.width, height: root.fittingSize.height)) }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
    }

    /// The window as it would look on a Retina display.
    func picture() throws -> NSBitmapImageRep {
        let view = window.styleMask.contains(.titled) ? root.superview! : root!
        let size = view.bounds.size
        let picture = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2), bitsPerSample: 8,
                                                    samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        picture.size = size
        view.cacheDisplay(in: view.bounds, to: picture)
        return picture
    }

    // MARK: Using it like VoiceOver would

    /// Not every element SwiftUI makes says that it conforms to `NSAccessibilityProtocol`, so they are asked dynamically.
    private func elements() -> [AnyObject] {
        var found: [AnyObject] = [], open: [AnyObject] = [root]
        while let next = open.popLast() {
            found.append(next)
            open += (next.accessibilityChildren?() ?? []).reversed().map { $0 as AnyObject }
        }
        return found
    }

    private func label(of element: AnyObject) -> String? { element.accessibilityLabel?() ?? nil }

    /// What VoiceOver would read, in its order.
    var spoken: [String] {
        let value = NSSelectorFromString("accessibilityValue")
        return elements().map { [label(of: $0), $0.responds(to: value) ? $0.perform(value)?.takeUnretainedValue() as? String : nil].compactMap(\.self).filter { !$0.isEmpty }.joined(separator: ": ") }.filter { !$0.isEmpty }
    }

    /// Waits for something a real server has to do first.
    func wait(_ what: Comment, for condition: () throws -> Bool) async rethrows {
        for _ in 0..<100 { if try condition() { return } else { await settle(2) } }
        Issue.record("Still waiting: \(what). \(session.notice?.message ?? "No notice")")
    }

    /// Types into the field with this label or placeholder, replacing what is there.
    func type(_ text: String, into name: String) async {
        func fields(in view: NSView) -> [NSTextField] { view.subviews.flatMap { ($0 as? NSTextField).map { [$0] } ?? fields(in: $0) } }
        func names(of field: NSTextField) -> [String] { [field.accessibilityLabel(), field.placeholderString, field.placeholderAttributedString?.string].compactMap(\.self) }
        // Asking for the controls once makes SwiftUI name its fields.
        _ = spoken
        await settle()
        guard let field = fields(in: root).first(where: { $0.isEditable && names(of: $0).contains(name) }) else {
            Issue.record("No field “\(name)” in \(fields(in: root).map(names))")
            return
        }
        window.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
        field.currentEditor()?.insertText(text)
        await settle()
    }

    private func control(_ label: String) -> AnyObject? {
        elements().first { self.label(of: $0) == label && $0.isAccessibilityEnabled?() == true }
    }

    func canPress(_ label: String) -> Bool { control(label) != nil }

    func press(_ label: String) async {
        guard let element = control(label) else {
            Issue.record("No “\(label)” to press in \(spoken)")
            return
        }
        _ = element.accessibilityPerformPress?()
        await settle()
    }
}

/// A window that is on no screen would otherwise draw at 1x.
private final class RetinaWindow: NSWindow {
    override var backingScaleFactor: CGFloat { 2 }
}

/// Tests must not touch the Keychain.
private final class MemoryTokens: TokenStore {
    private let tokens = Mutex<[URL: String]>([:])
    func token(for server: URL) -> String? { tokens.withLock { $0[server] } }
    func setToken(_ token: String?, for server: URL) { tokens.withLock { $0[server] = token } }
}

private struct NoSystem: ServiceSystem {
    var registration: ServicePlan.Registration { .none }
    var isTemporary: Bool { false }
    func portOwner() async -> PortOwner? { nil }
    func register() throws {}
    func unregister() async throws {}
}

/// Serves each stage its demo's answers.
private final class Answers: URLProtocol, @unchecked Sendable {
    struct Entry: @unchecked Sendable { let demo: Demo }
    static let demos = Mutex<[String: Entry]>([:])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let stage = request.value(forHTTPHeaderField: "Authorization")?.replacing("Bearer ", with: "") ?? ""
        guard let url = request.url, let entry = Self.demos.withLock({ $0[stage] }) else { return }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: entry.demo.answer(to: url.path()))
        client?.urlProtocolDidFinishLoading(self)
    }
}
