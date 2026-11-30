import AppKit
import Observation
import SwiftUI

@main
@MainActor
final class WattMacAppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSWindowDelegate {
    private static var sharedDelegate: WattMacAppDelegate?

    private var store: EnergyMonitorStore!
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var fallbackWindow: NSWindow?
    private var eventMonitor: Any?
    private let hotKeyManager = GlobalHotKeyManager()

    static func main() {
        let app = NSApplication.shared
        let delegate = WattMacAppDelegate()
        sharedDelegate = delegate
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        store = EnergyMonitorStore()
        setupPopover()
        setupStatusItem()
        observeMenuBarAppearance()
        hotKeyManager.registerToggleShortcut { [weak self] in
            self?.toggleUI()
        }

        // Open immediately on launch so the user sees WattMac right away.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(180))
            self?.showUI()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showUI()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopGlobalClickMonitor()
        hotKeyManager.unregister()
        store?.prepareForTermination()
    }

    // MARK: - Setup

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        guard let button = statusItem.button else { return }
        button.imagePosition = .imageLeading
        button.target = self
        button.action = #selector(handleStatusItemClick(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        updateStatusButton()
    }

    private func setupPopover() {
        popover = NSPopover()
        popover.contentSize = NSSize(width: WattTheme.popoverWidth, height: WattTheme.popoverHeight)
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        popover.contentViewController = NSHostingController(rootView: PopoverRootView(store: store))
    }

    private func observeMenuBarAppearance() {
        withObservationTracking {
            _ = store.menuBarLabelText
            _ = store.menuBarSymbolName
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.updateStatusButton()
                self.observeMenuBarAppearance()
            }
        }
    }

    private func updateStatusButton() {
        guard let button = statusItem?.button else { return }
        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        if let image = NSImage(
            systemSymbolName: store.menuBarSymbolName,
            accessibilityDescription: "WattMac"
        )?.withSymbolConfiguration(symbolConfig) {
            image.isTemplate = true
            button.image = image
        }

        let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        button.attributedTitle = NSAttributedString(
            string: " " + store.menuBarLabelText,
            attributes: [.font: font]
        )
    }

    // MARK: - Actions

    @objc private func handleStatusItemClick(_ sender: Any?) {
        guard let event = NSApp.currentEvent else {
            toggleUI()
            return
        }

        if event.type == .rightMouseUp {
            showContextMenu()
        } else {
            toggleUI()
        }
    }

    private func toggleUI() {
        if popover.isShown {
            closePopover()
        } else if let window = fallbackWindow, window.isVisible {
            window.orderOut(nil)
            store.popoverDidClose()
        } else {
            showUI()
        }
    }

    private func showUI() {
        NSApp.activate(ignoringOtherApps: true)

        if let button = statusItem.button,
           let buttonWindow = button.window,
           buttonWindow.isVisible,
           button.bounds.width > 0 {
            fallbackWindow?.orderOut(nil)
            if !popover.isShown {
                popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
                popover.contentViewController?.view.window?.makeKey()
                startGlobalClickMonitor()
            }
        } else {
            // Fallback floating window if the status item is hidden (e.g. behind MacBook notch).
            showFallbackWindow()
        }
    }

    private func closePopover() {
        popover.performClose(nil)
        stopGlobalClickMonitor()
    }

    private func showFallbackWindow() {
        if fallbackWindow == nil {
            let panel = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: WattTheme.popoverWidth, height: WattTheme.popoverHeight),
                styleMask: [.titled, .closable, .fullSizeContentView, .utilityWindow],
                backing: .buffered,
                defer: false
            )
            panel.titleVisibility = .hidden
            panel.titlebarAppearsTransparent = true
            panel.isFloatingPanel = true
            panel.level = .floating
            panel.isMovableByWindowBackground = true
            panel.delegate = self
            panel.contentViewController = NSHostingController(rootView: PopoverRootView(store: store))
            fallbackWindow = panel
        }

        if let panel = fallbackWindow {
            if let screen = NSScreen.main {
                let frame = screen.visibleFrame
                let x = frame.maxX - WattTheme.popoverWidth - 16
                let y = frame.maxY - WattTheme.popoverHeight - 12
                panel.setFrameOrigin(NSPoint(x: x, y: y))
            }
            panel.makeKeyAndOrderFront(nil)
            store.popoverDidOpen()
        }
    }

    private func showContextMenu() {
        let menu = NSMenu()
        menu.addItem(withTitle: "Ouvrir WattMac", action: #selector(menuOpen), keyEquivalent: "")
        menu.addItem(withTitle: "Actualiser", action: #selector(menuRefresh), keyEquivalent: "r")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quitter WattMac", action: #selector(menuQuit), keyEquivalent: "q")
        for item in menu.items {
            item.target = self
        }
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func menuOpen() {
        showUI()
    }

    @objc private func menuRefresh() {
        store.refreshNow()
    }

    @objc private func menuQuit() {
        NSApp.terminate(nil)
    }

    // MARK: - NSPopoverDelegate

    func popoverWillShow(_ notification: Notification) {
        store.popoverDidOpen()
    }

    func popoverDidClose(_ notification: Notification) {
        store.popoverDidClose()
        stopGlobalClickMonitor()
    }

    // MARK: - NSWindowDelegate (Fallback Floating Window)

    func windowWillClose(_ notification: Notification) {
        if (notification.object as? NSWindow) === fallbackWindow {
            store.popoverDidClose()
        }
    }

    // MARK: - Dismiss on Outside Click

    private func startGlobalClickMonitor() {
        stopGlobalClickMonitor()
        eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.popover.isShown else { return }
                self.closePopover()
            }
        }
    }

    private func stopGlobalClickMonitor() {
        if let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
            eventMonitor = nil
        }
    }
}
