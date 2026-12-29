#if os(macOS)
import AppKit
import Foundation
import SwiftUI

private final class FleetConsoleWindow: NSWindow {
    var onKeyCommand: ((String, NSEvent.ModifierFlags) -> Bool)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if onKeyCommand?(chars, flags) == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

@MainActor
public final class FleetConsoleWindowController: NSObject, NSWindowDelegate {
    public static let shared = FleetConsoleWindowController()
    public static let frameAutosaveName = NSWindow.FrameAutosaveName("OPLFleetConsoleMainWindow")

    private static let styleMask: NSWindow.StyleMask = [
        .titled,
        .closable,
        .miniaturizable,
        .resizable,
        .fullSizeContentView,
    ]

    public let store: FleetGPUConsoleStore
    private var window: FleetConsoleWindow?
    private var promotedToRegularPolicy = false

    public var isWindowOpen: Bool {
        window?.isVisible == true
    }

    public init(store: FleetGPUConsoleStore? = nil) {
        self.store = store ?? .shared
        super.init()
    }

    public static func defaultWindowFrame(visibleFrame: NSRect) -> NSRect {
        let safeW = max(1040, visibleFrame.width)
        let safeH = max(660, visibleFrame.height)
        let width = min(max(floor(safeW * 0.82), 1160), min(1480, safeW))
        let height = min(max(floor(safeH * 0.82), 740), min(940, safeH))
        let x = visibleFrame.origin.x + floor((visibleFrame.width - width) * 0.5)
        let y = visibleFrame.origin.y + floor((visibleFrame.height - height) * 0.5)
        return NSRect(x: x, y: y, width: width, height: height)
    }

    public func show(tab: FleetGPUConsoleTab? = nil, activateApp: Bool = true) {
        if let tab {
            store.switchTab(tab)
        }
        if activateApp, NSApp.activationPolicy() == .accessory {
            promotedToRegularPolicy = true
            NSApp.setActivationPolicy(.regular)
        }

        let consoleWindow = ensureWindow()
        if consoleWindow.isMiniaturized {
            consoleWindow.deminiaturize(nil)
        }
        store.setConsoleWindowVisibility(visible: true, miniaturized: false)

        if activateApp {
            consoleWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        } else {
            consoleWindow.orderBack(nil)
        }
    }

    public func hideToMenuBar() {
        window?.orderOut(nil)
        store.setConsoleWindowVisibility(visible: false, miniaturized: false)
        restoreAccessoryPolicyIfEligible()
    }

    public func closeIfOpen() {
        store.setConsoleWindowVisibility(visible: false, miniaturized: false)
        if let window {
            window.delegate = nil
            window.onKeyCommand = nil
            window.orderOut(nil)
            window.close()
        }
        window = nil
        restoreAccessoryPolicyIfEligible()
    }

    /// Testable keyboard shortcut router (`⌘1`–`⌘4`, `⌘R`, `⌘F`, `⌘W`).
    @discardableResult
    public func handleKeyEquivalent(characters: String, modifierFlags: NSEvent.ModifierFlags) -> Bool {
        let cleanFlags = modifierFlags.intersection([.command, .option, .control, .shift])
        guard cleanFlags == .command else { return false }
        switch characters.lowercased() {
        case "1":
            store.switchTab(.nodes)
            return true
        case "2":
            store.switchTab(.services)
            return true
        case "3":
            store.switchTab(.models)
            return true
        case "4":
            store.switchTab(.activity)
            return true
        case "r":
            Task { @MainActor [weak self] in
                await self?.store.forceFreshRefresh()
            }
            return true
        case "f":
            store.focusSearchField()
            return true
        case "w":
            hideToMenuBar()
            return true
        default:
            return false
        }
    }

    private func ensureWindow() -> FleetConsoleWindow {
        if let window {
            return window
        }

        let visibleFrame = NSScreen.main?.visibleFrame
            ?? NSScreen.screens.first?.visibleFrame
            ?? NSRect(x: 80, y: 80, width: 1440, height: 900)
        let initialRect = Self.defaultWindowFrame(visibleFrame: visibleFrame)

        let rootView = FleetConsoleRootView(
            store: store,
            onCloseToMenuBar: { [weak self] in self?.hideToMenuBar() }
        )
        let hostingView = NSHostingView(rootView: rootView)
        hostingView.autoresizingMask = [.width, .height]

        let newWindow = FleetConsoleWindow(
            contentRect: initialRect,
            styleMask: Self.styleMask,
            backing: .buffered,
            defer: false
        )
        newWindow.title = "OPL Fleet 算力控制台"
        newWindow.subtitle = "异构算力 · 显存仲裁 · 声明式模型版本"
        newWindow.toolbarStyle = .unified
        newWindow.titlebarSeparatorStyle = .line
        newWindow.isReleasedWhenClosed = false
        newWindow.minSize = NSSize(width: 1040, height: 660)
        newWindow.contentView = hostingView
        newWindow.delegate = self
        _ = newWindow.setFrameUsingName(Self.frameAutosaveName)
        newWindow.setFrameAutosaveName(Self.frameAutosaveName)
        newWindow.onKeyCommand = { [weak self] chars, flags in
            self?.handleKeyEquivalent(characters: chars, modifierFlags: flags) ?? false
        }

        self.window = newWindow
        return newWindow
    }

    private func restoreAccessoryPolicyIfEligible() {
        guard promotedToRegularPolicy else { return }
        if !MatrixViewportWindowController.shared.isWindowOpen {
            promotedToRegularPolicy = false
            NSApp.setActivationPolicy(.accessory)
        }
    }

    // MARK: - NSWindowDelegate

    public func windowShouldClose(_ sender: NSWindow) -> Bool {
        hideToMenuBar()
        return false
    }

    public func windowDidMiniaturize(_ notification: Notification) {
        store.setConsoleWindowVisibility(visible: true, miniaturized: true)
    }

    public func windowDidDeminiaturize(_ notification: Notification) {
        store.setConsoleWindowVisibility(visible: true, miniaturized: false)
    }
}
#endif
