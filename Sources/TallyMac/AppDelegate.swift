import AppKit
import SwiftUI
import TallyClient

/// The menu bar items, the popover below them and the settings window.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSWindowDelegate {
    private let model = AppModel()
    private var tallyItem: NSStatusItem!
    private var pins: [Pin] = []
    private let popover = NSPopover()
    private var popoverNavigator = Navigator(.popover)
    private let settingsNavigator = Navigator(.settings)
    private var settingsWindow: NSWindow?
    private var monitors: [Any] = []

    private struct Pin {
        let id: Subscription.ID
        let item: NSStatusItem
        let view: NSHostingView<PinContent>
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.mainMenu = mainMenu()
        tallyItem = addItem(length: 26)
        tallyItem.button?.image = NSImage(data: Data(Theme.menuGlyph.utf8))
        tallyItem.button?.image?.isTemplate = true
        tallyItem.button?.setAccessibilityLabel("Tally")
        popover.behavior = .transient
        popover.animates = false
        popover.hasFullSizeContent = true
        popover.delegate = self
        model.start()
        Task { [weak self, model] in
            for await (state, now) in Observations({ (model.session.state, model.session.now) }) { self?.showPins(state, now: now) }
        }
        Task { [weak self, model] in
            for await appearance in Observations({ model.appearance }) {
                self?.popover.appearance = appearance.appKit
                self?.settingsWindow?.appearance = appearance.appKit
            }
        }
    }

    /// macOS or a menu bar manager can hide Tally's items. Opening the app again still leads somewhere.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showSettings(.accounts)
        return false
    }

    // MARK: Menu bar

    private func addItem(length: CGFloat) -> NSStatusItem {
        let item = NSStatusBar.system.statusItem(withLength: length)
        item.button?.target = self
        item.button?.action = #selector(clicked)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        return item
    }

    private func showPins(_ state: TallyState?, now: Date) {
        guard let state else { return }
        let shown = state.pins.filter { state.subscription($0) != nil }
        if shown != pins.map(\.id) {
            for pin in pins { NSStatusBar.system.removeStatusItem(pin.item) }
            // macOS puts each new item to the left of the last one.
            pins = shown.reversed().map { id in
                let item = addItem(length: NSStatusItem.variableLength)
                let view = PinHostingView(rootView: PinContent(session: model.session, id: id))
                view.translatesAutoresizingMaskIntoConstraints = false
                if let button = item.button {
                    // The menu bar gives a new button its height only later.
                    button.addSubview(view)
                    NSLayoutConstraint.activate([view.leadingAnchor.constraint(equalTo: button.leadingAnchor),
                                                 view.centerYAnchor.constraint(equalTo: button.centerYAnchor)])
                }
                return Pin(id: id, item: item, view: view)
            }.reversed()
        }
        for pin in pins {
            guard let button = pin.item.button, let subscription = state.subscription(pin.id) else { continue }
            let description = state.pinDescription(subscription, now: now)
            if button.toolTip != description {
                button.toolTip = description
                button.setAccessibilityLabel(description)
            }
            let width = pin.view.fittingSize.width
            if pin.item.length != width { pin.item.length = width }
        }
    }

    @objc private func clicked(_ button: NSStatusBarButton) {
        let event = NSApplication.shared.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            contextMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 5), in: button)
            return
        }
        let pin = pins.first { $0.item.button === button }
        togglePopover(from: button, route: pin.map { .account($0.id) })
    }

    private func contextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(withTitle: "Settings…", action: #selector(showGeneral), keyEquivalent: ",").target = self
        let refresh = menu.addItem(withTitle: "Refresh usage", action: #selector(refresh), keyEquivalent: "")
        refresh.target = self
        refresh.isEnabled = !model.session.isLocked
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Tally", action: #selector(NSApplication.terminate), keyEquivalent: "q")
        return menu
    }

    @objc private func refresh() { Task { await model.session.refresh() } }

    // MARK: Popover

    private func togglePopover(from button: NSStatusBarButton, route: Navigator.Route?) {
        let wasHere = popover.isShown && popover.contentViewController?.representedObject as? NSStatusBarButton === button
        popover.close()
        if wasHere { return }
        let height = (button.window?.screen ?? NSScreen.main)?.visibleFrame.height ?? Theme.popover.height
        popoverNavigator = Navigator(.popover)
        if let route { popoverNavigator.open(route) }
        let content = NSHostingController(rootView: PopoverContent(model: model, navigator: popoverNavigator, actions: .init(
            showSettings: { [weak self] in self?.showSettings($0) },
            installUpdate: { [weak self] in
                self?.popover.close()
                self?.model.updater.checkForUpdates()
            },
            quit: { NSApplication.shared.terminate(nil) })))
        content.sizingOptions = []
        // A popover takes its size from its content, not from its own `contentSize`.
        let size = NSSize(width: Theme.popover.width, height: min(Theme.popover.height, height - 24))
        content.preferredContentSize = size
        content.representedObject = button
        popover.contentViewController = content
        model.session.tick()
        NSApplication.shared.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        // The content also fills the popover's frame and arrow, whose size is only known now.
        let frame = content.view.safeAreaInsets
        content.preferredContentSize = NSSize(width: size.width + frame.left + frame.right, height: size.height + frame.top + frame.bottom)
        content.view.window?.makeKey()
    }

    func popoverDidShow(_ notification: Notification) {
        model.session.visibleSurfaces.insert(.popover)
        // A menu bar app is not always told about clicks elsewhere, so a transient popover can stay behind.
        if let outside = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown], handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.popover.close() }
        }) { monitors.append(outside) }
        // Escape goes back one step first. The popover itself would close at once. Its keys arrive at the window it hangs from.
        if let escape = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            let isHandled = MainActor.assumeIsolated {
                guard let self, event.keyCode == 53, self.popover.contentViewController?.view.window?.isKeyWindow == true else { return false }
                if !self.popoverNavigator.back() { self.popover.close() }
                return true
            }
            return isHandled ? nil : event
        }) { monitors.append(escape) }
    }

    func popoverDidClose(_ notification: Notification) {
        model.session.visibleSurfaces.remove(.popover)
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        // A closed popover must not keep updating views that nobody sees.
        popover.contentViewController = nil
    }

    /// Becoming active gives the keyboard to the settings window when that is open too.
    func applicationDidBecomeActive(_ notification: Notification) {
        if popover.isShown { popover.contentViewController?.view.window?.makeKey() }
    }

    func applicationDidResignActive(_ notification: Notification) { popover.close() }

    // MARK: Settings

    @objc private func showGeneral() { showSettings(.general) }

    private func showSettings(_ pane: Navigator.Pane) {
        popover.close()
        settingsNavigator.pane = pane
        if settingsWindow == nil {
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: Theme.settings),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.title = "Tally Settings"
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.isReleasedWhenClosed = false
            window.appearance = model.appearance.appKit
            let content = NSHostingController(rootView: SettingsContent(model: model, navigator: settingsNavigator))
            content.sizingOptions = []
            window.contentViewController = content
            window.contentMinSize = Theme.settingsMinimum
            window.setContentSize(Theme.settings)
            window.center()
            window.setFrameAutosaveName("Settings")
            window.delegate = self
            settingsWindow = window
        }
        model.session.visibleSurfaces.insert(.settings)
        model.session.tick()
        NSApplication.shared.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        model.session.visibleSurfaces.remove(.settings)
        settingsNavigator.home()
        settingsWindow = nil
    }

    // MARK: Main menu

    /// A menu bar app shows no menus, but its keyboard shortcuts only work through them.
    private func mainMenu() -> NSMenu {
        let app = NSMenu()
        app.addItem(withTitle: "Settings…", action: #selector(showGeneral), keyEquivalent: ",").target = self
        app.addItem(withTitle: "Quit Tally", action: #selector(NSApplication.terminate), keyEquivalent: "q")
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll), keyEquivalent: "a")
        let window = NSMenu(title: "Window")
        window.addItem(withTitle: "Close", action: #selector(NSWindow.performClose), keyEquivalent: "w")
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize), keyEquivalent: "m")
        let main = NSMenu()
        for menu in [app, edit, window] {
            let item = NSMenuItem(title: menu.title, action: nil, keyEquivalent: "")
            item.submenu = menu
            main.addItem(item)
        }
        return main
    }
}

/// Lets the status item's own button take the clicks, so it highlights like any other.
private final class PinHostingView: NSHostingView<PinContent> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct PinContent: View {
    let session: Session
    let id: Subscription.ID
    var body: some View {
        if let state = session.state, let subscription = state.subscription(id), let artwork = state.artwork(of: id) {
            PinView(subscription: subscription, artwork: artwork, now: session.now)
        }
    }
}

private struct PopoverContent: View {
    @Bindable var model: AppModel
    let navigator: Navigator
    let actions: PopoverView.Actions
    var body: some View {
        PopoverView(appearance: $model.appearance, service: model.service, update: model.updater.pendingVersion, actions: actions)
            .environment(model.session).environment(navigator)
    }
}

private struct SettingsContent: View {
    @Bindable var model: AppModel
    let navigator: Navigator
    var body: some View {
        SettingsView(appearance: $model.appearance, service: model.service, updater: model.updater, loginItem: model.loginItem)
            .environment(model.session).environment(navigator)
    }
}
