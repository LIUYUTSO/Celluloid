//
//  CelluloidApp.swift
//  Celluloid
//
//  Created by Jake Spurlock on 12/11/25.
//

import SwiftUI

@main
struct CelluloidApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        // The menu bar icon and control panel are managed by PanelController
        Settings {
            EmptyView()
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var cameraManager: CameraManager?

    @MainActor
    func applicationDidFinishLaunching(_ notification: Notification) {
        let cameraManager = CameraManager()
        self.cameraManager = cameraManager
        PanelController.shared.setUp(cameraManager: cameraManager)
    }

    // Closing windows never quits; quit from the menu bar icon's right-click menu
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// Command-Q hides to the menu bar instead of quitting. Other quits (menu, logout) go through.
    @MainActor
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if let event = NSApp.currentEvent, event.type == .keyDown,
           event.modifierFlags.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "q" {
            PanelController.shared.hide()
            return .terminateCancel
        }
        return .terminateNow
    }

    @MainActor
    func applicationWillTerminate(_ notification: Notification) {
        // Don't leave the virtual camera frozen on the last frame after quitting
        if cameraManager?.isStreaming == true {
            cameraManager?.sendBlackFrame()
        }
        cameraManager?.disconnectSink()
    }
}
