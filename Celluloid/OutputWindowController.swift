//
//  OutputWindowController.swift
//  Celluloid
//

import SwiftUI
import AppKit
import Combine

/// Borderless pop-out window showing the rendered output (filters + crop)
@MainActor
final class OutputWindowController: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = OutputWindowController()

    private static let pinnedKey = "outputWindowPinned"
    private static let frameName = "CelluloidOutputWindow"

    @Published private(set) var isOpen = false
    @Published private(set) var isPinned = UserDefaults.standard.bool(forKey: pinnedKey)

    private var window: NSWindow?
    private weak var cameraManager: CameraManager?

    func toggle(cameraManager: CameraManager) {
        if isOpen {
            close()
        } else {
            open(cameraManager: cameraManager)
        }
    }

    func open(cameraManager: CameraManager) {
        self.cameraManager = cameraManager
        let window = window ?? makeWindow(cameraManager: cameraManager)
        if !isOpen {
            isOpen = true
            cameraManager.outputWindowOpened()
        }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    func close() {
        window?.close()
    }

    func togglePin() {
        isPinned.toggle()
        UserDefaults.standard.set(isPinned, forKey: Self.pinnedKey)
        window?.level = isPinned ? .floating : .normal
    }

    // MARK: - NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        guard isOpen else { return }
        isOpen = false
        cameraManager?.outputWindowClosed()
    }

    // MARK: - Window setup

    private func makeWindow(cameraManager: CameraManager) -> NSWindow {
        // Ignore the hidden titlebar's safe area so there's no empty strip on top
        let contentView = OutputView()
            .environmentObject(cameraManager)
            .ignoresSafeArea()

        let width = CGFloat(CelluloidShared.width) / 2
        let height = CGFloat(CelluloidShared.height) / 2
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            // Titled (for resizing and the shadow) but with the title bar hidden, so it looks borderless
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Celluloid Output"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            window.standardWindowButton(button)?.isHidden = true
        }
        window.level = isPinned ? .floating : .normal
        window.contentAspectRatio = NSSize(width: CelluloidShared.width, height: CelluloidShared.height)
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.backgroundColor = .black
        window.contentView = NSHostingView(rootView: contentView)

        if !window.setFrameUsingName(Self.frameName) {
            window.center()
        }
        window.setFrameAutosaveName(Self.frameName)

        self.window = window
        return window
    }
}

/// Rendered output with hover controls (streaming, pin, close)
struct OutputView: View {
    @EnvironmentObject var cameraManager: CameraManager
    @ObservedObject private var controller = OutputWindowController.shared
    @State private var isHovering = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black

            if let frame = cameraManager.outputFrame {
                Image(decorative: frame, scale: 1.0)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            }

            // Same streaming indicator as the preview, always visible
            if cameraManager.isStreaming {
                BreathingDot()
                    .padding(8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }

            if isHovering {
                HStack(spacing: 6) {
                    OutputControlButton(
                        systemImage: cameraManager.isStreaming ? "stop.fill" : "play.fill",
                        help: cameraManager.isStreaming ? "Stop Streaming" : "Start Streaming"
                    ) {
                        cameraManager.isStreaming.toggle()
                    }
                    OutputControlButton(
                        systemImage: controller.isPinned ? "pin.fill" : "pin",
                        help: controller.isPinned ? "Unpin" : "Keep on top",
                        isActive: controller.isPinned
                    ) {
                        controller.togglePin()
                    }
                    OutputControlButton(systemImage: "xmark", help: "Close") {
                        controller.close()
                    }
                }
                .padding(8)
                .transition(.opacity)
            }
        }
        .contentShape(Rectangle())
        .gesture(WindowDragGesture())
        .allowsWindowActivationEvents(true)
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.15)) {
                isHovering = hovering
            }
        }
    }
}

struct OutputControlButton: View {
    let systemImage: String
    let help: String
    var isActive = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(isActive ? .accentColor : .white)
                .frame(width: 24, height: 24)
                .background(Circle().fill(Color.black.opacity(0.6)))
        }
        .buttonStyle(.plain)
        .help(help)
    }
}
