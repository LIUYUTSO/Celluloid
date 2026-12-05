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

    @MainActor
    func applicationWillTerminate(_ notification: Notification) {
        // Don't leave the virtual camera frozen on the last frame after quitting
        if cameraManager?.isStreaming == true {
            cameraManager?.sendBlackFrame()
        }
        cameraManager?.disconnectSink()
    }
}
