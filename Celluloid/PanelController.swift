//
//  PanelController.swift
//  Celluloid
//

import SwiftUI
import AppKit
import Combine

/// Owns the menu bar icon and the movable control panel it opens.
/// Unpinned the panel is a normal window; pinned it floats above other apps.
@MainActor
final class PanelController: NSObject, ObservableObject {
    static let shared = PanelController()

    private static let pinnedKey = "panelPinned"
    private static let frameName = "CelluloidPanel"

    // Pinned by default until the user unpins it
    @Published private(set) var isPinned = UserDefaults.standard.object(forKey: pinnedKey) as? Bool ?? true

    private var statusItem: NSStatusItem?
    private var panel: NSPanel?
    private var cameraManager: CameraManager?
    private var cancellables = Set<AnyCancellable>()

    func setUp(cameraManager: CameraManager) {
        self.cameraManager = cameraManager

        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.target = self
        statusItem.button?.action = #selector(statusItemClicked)
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        self.statusItem = statusItem

        cameraManager.$isStreaming
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isStreaming in self?.updateStatusIcon(isStreaming: isStreaming) }
            .store(in: &cancellables)
    }

    func togglePin() {
        isPinned.toggle()
        UserDefaults.standard.set(isPinned, forKey: Self.pinnedKey)
        panel?.level = isPinned ? .floating : .normal
    }

    // MARK: - Showing and hiding

    @objc private func statusItemClicked() {
        if let event = NSApp.currentEvent,
           event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            showQuitMenu()
            return
        }
        // 釘住時面板永遠在最上層，看得到就收；沒釘住時可能被別的視窗蓋住，App 不在前景就先叫到前面
        if let panel, panel.isVisible, isPinned || NSApp.isActive {
            hide()
        } else {
            show()
        }
    }

    /// Right-click menu; the only way to quit the app
    private func showQuitMenu() {
        guard let statusItem else { return }
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Quit A CAM", action: #selector(NSApplication.terminate(_:)), keyEquivalent: ""))
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    private func show() {
        let panel = panel ?? makePanel()
        if !panel.isVisible {
            cameraManager?.previewWindowOpened()
        }
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
    }

    func hide() {
        panel?.orderOut(nil)
        cameraManager?.previewWindowClosed()
    }

    private func makePanel() -> NSPanel {
        // Ignore the hidden titlebar's safe area, otherwise it shows up as an empty strip above the header
        let contentView = ContentView()
            .environmentObject(cameraManager!)
            .ignoresSafeArea()

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 700),
            styleMask: [.titled, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            panel.standardWindowButton(button)?.isHidden = true
        }
        panel.hidesOnDeactivate = false
        panel.level = isPinned ? .floating : .normal
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.contentView = NSHostingView(rootView: contentView)

        // First launch: open under the menu bar icon. After that, reopen where the user left it.
        if !panel.setFrameUsingName(Self.frameName) {
            positionBelowStatusItem(panel)
        }
        panel.setFrameAutosaveName(Self.frameName)

        self.panel = panel
        return panel
    }

    private func positionBelowStatusItem(_ panel: NSPanel) {
        guard let buttonFrame = statusItem?.button?.window?.frame else {
            panel.center()
            return
        }
        let size = panel.frame.size
        panel.setFrameOrigin(NSPoint(x: buttonFrame.midX - size.width / 2, y: buttonFrame.minY - size.height - 4))
    }

    /// Not streaming: plain template camera. Streaming: green camera with a red dot at the bottom right.
    private func updateStatusIcon(isStreaming: Bool) {
        guard let button = statusItem?.button else { return }
        guard isStreaming else {
            button.image = NSImage(systemSymbolName: "camera", accessibilityDescription: "A CAM")
            button.image?.isTemplate = true
            return
        }

        let camera = NSImage(systemSymbolName: "camera.fill", accessibilityDescription: "A CAM streaming")?
            .withSymbolConfiguration(.init(paletteColors: [.systemGreen]))
        let size = camera?.size ?? NSSize(width: 18, height: 14)
        let dotDiameter: CGFloat = 6
        let image = NSImage(size: size, flipped: false) { rect in
            camera?.draw(in: rect)
            NSColor.systemRed.setFill()
            NSBezierPath(ovalIn: NSRect(x: rect.maxX - dotDiameter, y: rect.minY, width: dotDiameter, height: dotDiameter)).fill()
            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = "A CAM streaming"
        button.image = image
    }
}
