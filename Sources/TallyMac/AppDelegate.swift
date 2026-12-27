import AppKit
import SwiftUI
import TallyClient
import UserNotifications

/// The menu bar item, the popover below it and the settings window.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSWindowDelegate, UNUserNotificationCenterDelegate {
    private let model = AppModel()
    private var item: NSStatusItem!
    private let label = MenuBarHostingView(rootView: MenuBarLabel(state: nil, now: .now))
    private let popover = NSPopover()
    private var popoverNavigator = Navigator(.popover)
    private let settingsNavigator = Navigator(.settings)
    private var settingsWindow: NSWindow?
    private var monitors: [Any] = []

    func applicationWillFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.mainMenu = mainMenu()
        addItem()
        popover.behavior = .transient
        popover.animates = false
        popover.hasFullSizeContent = true
        popover.delegate = self
        model.start()
        Task { [weak self, model] in
            for await (state, now) in Observations({ (model.session.state, model.session.now) }) { self?.updateItem(state, now: now) }
        }
        Task { [weak self, model] in
            for await appearance in Observations({ model.appearance }) {
                self?.popover.appearance = appearance.appKit
                self?.settingsWindow?.appearance = appearance.appKit
            }
        }
    }

    /// macOS or a menu bar manager can hide Tally's item. Opening the app again still leads somewhere.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showSettings(.accounts)
        return false
    }

    // MARK: Menu bar

    private func addItem() {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        // The name macOS gave the only item of earlier versions, so an update keeps its place.
        item.autosaveName = "Item-0"
        updateItem(nil, now: .now)
        guard let button = item.button else { return }
        button.target = self
        button.action = #selector(clicked)
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        // The menu bar gives a new button its height only later.
        label.translatesAutoresizingMaskIntoConstraints = false
        button.addSubview(label)
        NSLayoutConstraint.activate([label.leadingAnchor.constraint(equalTo: button.leadingAnchor), label.centerYAnchor.constraint(equalTo: button.centerYAnchor)])
    }

    private func updateItem(_ state: TallyState?, now: Date) {
        label.rootView = MenuBarLabel(state: state, now: now)
        let width = label.fittingSize.width
        if item.length != width { item.length = width }
        let description = state?.menuBarDescription(now: now) ?? "Tally"
        if let button = item.button, button.toolTip != description {
            button.toolTip = description
            button.setAccessibilityLabel(description)
        }
    }

    @objc private func clicked(_ button: NSStatusBarButton) {
        let event = NSApplication.shared.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            contextMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 5), in: button)
            return
        }
        togglePopover(from: button)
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

    private func togglePopover(from button: NSStatusBarButton) {
        if popover.isShown { return popover.close() }
        let height = (button.window?.screen ?? NSScreen.main)?.visibleFrame.height ?? Theme.popover.height
        popoverNavigator = Navigator(.popover)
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
private final class MenuBarHostingView: NSHostingView<MenuBarLabel> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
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
