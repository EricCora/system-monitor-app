import AppKit

/// Starts from AppKit because a SwiftUI `App` whose only scene is `Settings`
/// creates that window at launch, where it re-renders on every sample even when hidden.
@main
enum PulseBarApp {
    static func main() {
        MainActor.assumeIsolated {
            let application = NSApplication.shared
            let delegate = PulseBarApplicationDelegate()
            application.delegate = delegate
            application.mainMenu = PulseBarMainMenu.make(delegate: delegate)
            application.setActivationPolicy(.accessory)
            withExtendedLifetime(delegate) {
                application.run()
            }
        }
    }
}

/// SwiftUI no longer provides these, and text fields need the Edit commands for
/// their keyboard shortcuts to work.
enum PulseBarMainMenu {
    @MainActor
    static func make(delegate: PulseBarApplicationDelegate) -> NSMenu {
        let mainMenu = NSMenu()

        let appMenu = submenu(titled: "PulseBar", in: mainMenu)
        let settings = appMenu.addItem(
            withTitle: "Settings…",
            action: #selector(PulseBarApplicationDelegate.showSettingsFromMenu(_:)),
            keyEquivalent: ","
        )
        settings.target = delegate
        appMenu.addItem(.separator())
        let quit = appMenu.addItem(
            withTitle: "Quit PulseBar",
            action: #selector(PulseBarApplicationDelegate.quitFromMenu(_:)),
            keyEquivalent: "q"
        )
        quit.target = delegate

        let editMenu = submenu(titled: "Edit", in: mainMenu)
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        let windowMenu = submenu(titled: "Window", in: mainMenu)
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")

        return mainMenu
    }

    @MainActor
    private static func submenu(titled title: String, in mainMenu: NSMenu) -> NSMenu {
        let item = mainMenu.addItem(withTitle: title, action: nil, keyEquivalent: "")
        let menu = NSMenu(title: title)
        item.submenu = menu
        return menu
    }
}
