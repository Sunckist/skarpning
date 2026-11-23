import AppKit

@main
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var model: AppModel?

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        // Not in the Dock, the app switcher or the menu bar: there is nothing
        // to switch to, since the app has no windows of its own besides the
        // picker, and it quits from the control panel.
        app.setActivationPolicy(.accessory)
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = makeMainMenu()
        NSApp.applicationIconImage = AppIcon.applicationIcon()
        // No window of its own: the window picker first, then the overlay
        // and a small control panel on the chosen window.
        let model = AppModel()
        self.model = model
        NSApp.activate(ignoringOtherApps: true)
        model.chooseWindow()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // The app has no regular windows; it quits from the control panel.
        false
    }

    /// Not shown, since the app has no menu bar, but it gives ⌘Q and ⌘H
    /// while the app is active, e.g. in the window picker.
    private func makeMainMenu() -> NSMenu {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About Skärpning!",
                        action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
                        keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Skärpning!", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Skärpning!", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        return mainMenu
    }
}
