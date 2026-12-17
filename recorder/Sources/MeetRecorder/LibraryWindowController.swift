import RecorderCore
import AppKit
import LibraryUI
import SwiftUI

/// Owns the library + settings windows. While a window is open the app becomes a regular app (Dock icon,
/// main menu with Edit/Settings so ⌘C/⌘V/⌘Z/⌘, work in text fields); when all close it returns to
/// menu-bar-only.
@MainActor
final class LibraryWindowController: NSObject, NSWindowDelegate {
    private let model: LibraryModel
    private var window: NSWindow?
    private var settingsWindow: NSWindow?

    init(model: LibraryModel) {
        self.model = model
        super.init()
        model.openSettings = { [weak self] in self?.showSettings() }
    }

    func show() {
        if window == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1180, height: 720),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                  backing: .buffered, defer: false)
            window.title = "MeetRecorder"
            // The glass panels draw the whole window: the title bar disappears and the traffic lights float over the sidebar.
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.minSize = NSSize(width: 900, height: 560)
            window.contentView = NSHostingView(rootView: LibraryWindowView(model: model))
            window.setFrameAutosaveName("MeetRecorderLibrary")
            window.isReleasedWhenClosed = false
            window.delegate = self
            if window.frame.origin == .zero { window.center() }
            self.window = window
        }
        becomeRegularApp()
        model.start()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    @objc func showSettings() {
        if settingsWindow == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 600),
                                  styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.title = L("Pengaturan")
            window.contentView = NSHostingView(rootView: SettingsView(url: model.vocabularyURL, model: model))
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            settingsWindow = window
        }
        becomeRegularApp()
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow else { return }
        if closing === window { model.stopRefreshing() }
        let others = [window, settingsWindow].compactMap { $0 }.filter { $0 !== closing && $0.isVisible }
        if others.isEmpty { NSApp.setActivationPolicy(.accessory) }
    }

    private func becomeRegularApp() {
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
            NSApp.mainMenu = makeMainMenu()
        }
    }

    private func makeMainMenu() -> NSMenu {
        let main = NSMenu()

        let app = NSMenu()
        let settings = NSMenuItem(title: L("Pengaturan…"), action: #selector(showSettings), keyEquivalent: ",")
        settings.target = self
        app.addItem(settings)
        app.addItem(.separator())
        app.addItem(NSMenuItem(title: L("Keluar MeetRecorder"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        main.addItem(submenuItem("MeetRecorder", app))

        let edit = NSMenu(title: "Edit")
        edit.addItem(NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"))
        let redo = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(redo)
        edit.addItem(.separator())
        edit.addItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        edit.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        edit.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        edit.addItem(NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        main.addItem(submenuItem("Edit", edit))

        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(NSMenuItem(title: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"))
        windowMenu.addItem(NSMenuItem(title: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        main.addItem(submenuItem("Window", windowMenu))
        NSApp.windowsMenu = windowMenu
        return main
    }

    private func submenuItem(_ title: String, _ menu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }
}
