//
//  ContentView.swift
//  Celluloid
//
//  Created by Jake Spurlock on 12/11/25.
//

import SwiftUI
import ServiceManagement

struct ContentView: View {
    @EnvironmentObject var cameraManager: CameraManager
    @ObservedObject var extensionManager = ExtensionManager.shared
    @ObservedObject private var panelController = PanelController.shared
    @ObservedObject private var outputWindow = OutputWindowController.shared
    @ObservedObject private var spyRecorder = SpyRecorder.shared
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        VStack(spacing: 0) {
            // Header (fixed at top)
            HStack {
                Text("A CAM")
                    .font(.headline)
                Spacer()
                Button(action: {
                    panelController.togglePin()
                }) {
                    Image(systemName: panelController.isPinned ? "pin.fill" : "pin")
                        .foregroundColor(panelController.isPinned ? .accentColor : .secondary)
                }
                .buttonStyle(.plain)
                .help(panelController.isPinned ? "Unpin" : "Keep on top")
                Button(action: {
                    panelController.hide()
                }) {
                    Image(systemName: "minus.circle.fill")
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .help("Hide to menu bar")
                // Hides instead of quitting; quit from the menu bar icon's right-click menu
                Button(action: {
                    panelController.hide()
                }) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
            .gesture(WindowDragGesture())
            .allowsWindowActivationEvents(true)

            Divider()

            if cameraManager.permissionGranted {
                // Warning banner if extension needs enabling
                if extensionManager.needsCameraExtensionEnabled {
                    ExtensionWarningBanner(extensionManager: extensionManager)
                }

                // Scrollable content
                ScrollView {
                    VStack(spacing: 0) {
                        // Camera Preview with Crop Overlay. A camera facing you is mirrored like a mirror;
                        // a network camera (GoPro, phone) usually faces away, so it shows as-is, matching Pop Out
                        ZStack {
                            if cameraManager.hasUsableVideoSource {
                                let mirror: CGFloat = (cameraManager.selectedSource == .droidCam
                                    || cameraManager.selectedSource == .goProWiFi) ? 1 : -1
                                CameraPreviewView(image: cameraManager.currentFrame)
                                    .scaleEffect(x: mirror, y: 1)

                                CropOverlayView(cameraManager: cameraManager)
                                    .scaleEffect(x: mirror, y: 1)
                            } else {
                                Color.black
                                VStack(spacing: 8) {
                                    Image(systemName: "video.slash")
                                        .font(.system(size: 28))
                                    Text(cameraManager.selectedSource == nil ? "No camera found" : "Selected camera is unavailable")
                                        .font(.caption)
                                    Button("Refresh Cameras") {
                                        cameraManager.loadAvailableCameras()
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                                .foregroundStyle(.white)
                            }
                        }
                        // Outside the mirrored layers so the dot stays top-left
                        .overlay(alignment: .topLeading) {
                            if cameraManager.hasUsableVideoSource && cameraManager.isStreaming {
                                BreathingDot()
                                    .padding(8)
                            }
                        }
                        .overlay {
                            if (cameraManager.selectedSource == .droidCam || cameraManager.selectedSource == .goProWiFi)
                                && !cameraManager.networkSourceConnected {
                                Text("Connecting…")
                                    .font(.caption)
                                    .foregroundColor(.white)
                                    .offset(y: 24)
                            }
                        }
                        // Match the (rotated) source so the crop box lines up with the picture
                        .aspectRatio(cameraManager.sourceAspect, contentMode: .fit)
                        .cornerRadius(8)
                        .frame(width: 320, height: 180)
                        .padding()

                        // Virtual camera output toggle and output pop-out (centered below video)
                        HStack {
                            Button(action: {
                                cameraManager.isStreaming.toggle()
                            }) {
                                Label(
                                    cameraManager.isStreaming ? "Stop Streaming" : "Start Streaming",
                                    systemImage: cameraManager.isStreaming ? "stop.fill" : "play.fill"
                                )
                            }
                            .buttonStyle(.bordered)
                            .disabled(!cameraManager.hasUsableVideoSource)

                            Button(action: {
                                outputWindow.toggle(cameraManager: cameraManager)
                            }) {
                                Label(
                                    outputWindow.isOpen ? "Close Pop Out" : "Pop Out",
                                    systemImage: outputWindow.isOpen ? "pip.exit" : "pip.enter"
                                )
                            }
                            .buttonStyle(.bordered)
                            .disabled(!cameraManager.hasUsableVideoSource)

                            Button(action: {
                                cameraManager.spyMode.toggle()
                            }) {
                                Label("Spy", systemImage: spyRecorder.isRecording ? "record.circle.fill" : (cameraManager.spyMode ? "eye.fill" : "eye"))
                                    .foregroundColor(spyRecorder.isRecording ? .red : (cameraManager.spyMode ? .accentColor : .primary))
                            }
                            .buttonStyle(.bordered)
                            .disabled(!cameraManager.hasUsableVideoSource)
                            .help(cameraManager.spyMode ? (spyRecorder.isRecording ? "Recording: preview changed" : "Spy mode on: records when the preview changes") : "Spy mode: record when the preview changes")
                        }
                        .padding(.bottom, 8)

                        // Crop presets (below video, above camera selector)
                        CropPresetsRow(cameraManager: cameraManager)
                            .padding(.horizontal)
                            .padding(.bottom, 8)

                        FaceBlurRow(cameraManager: cameraManager)
                            .padding(.horizontal)
                            .padding(.bottom, 8)

                        BackgroundBlurRow(cameraManager: cameraManager)
                            .padding(.horizontal)
                            .padding(.bottom, 8)

                        // Source selector (Mac cameras + DroidCam + GoPro Wi-Fi) and rotation
                        HStack {
                            Picker("Camera", selection: Binding(
                                get: { cameraManager.selectedSource },
                                set: { if let source = $0 { cameraManager.switchSource(to: source) } }
                            )) {
                                ForEach(cameraManager.availableCameras, id: \.uniqueID) { camera in
                                    Text(camera.localizedName)
                                        .tag(CameraManager.VideoSource.camera(uniqueID: camera.uniqueID) as CameraManager.VideoSource?)
                                }
                                Text("DroidCam (Wi-Fi)")
                                    .tag(CameraManager.VideoSource.droidCam as CameraManager.VideoSource?)
                                Text("GoPro (Wi-Fi)")
                                    .tag(CameraManager.VideoSource.goProWiFi as CameraManager.VideoSource?)
                            }
                            .pickerStyle(.menu)

                            Button(action: {
                                cameraManager.rotateClockwise()
                            }) {
                                Image(systemName: "rotate.right")
                            }
                            .buttonStyle(.bordered)
                            .help("Rotate 90° (\(cameraManager.rotation)°)")

                            Button(action: {
                                cameraManager.loadAvailableCameras()
                            }) {
                                Image(systemName: "arrow.clockwise")
                            }
                            .buttonStyle(.bordered)
                            .help("Refresh connected cameras")
                        }
                        .padding(.horizontal)

                        if cameraManager.selectedSource == .droidCam {
                            HStack {
                                TextField("IP:Port", text: $cameraManager.droidCamAddress)
                                    .textFieldStyle(.roundedBorder)
                                    .onSubmit { cameraManager.reconnectDroidCam() }
                                Circle()
                                    .fill(cameraManager.networkSourceConnected ? Color.green : Color.orange)
                                    .frame(width: 8, height: 8)
                                    .help(cameraManager.networkSourceConnected ? "Connected" : "Connecting")
                            }
                            .padding(.horizontal)
                            .padding(.top, 4)
                        }

                        if cameraManager.selectedSource == .goProWiFi {
                            GoProWiFiFields(cameraManager: cameraManager)
                                .padding(.horizontal)
                                .padding(.top, 4)
                        }

                        if cameraManager.isGoProSource {
                            GoProLensPicker(cameraManager: cameraManager)
                                .padding(.horizontal)
                                .padding(.top, 4)
                        }

                        Divider()
                            .padding(.vertical, 8)

                        // Adjustments Section
                        AdjustmentsSection(cameraManager: cameraManager)
                            .padding(.horizontal)

                        // Virtual Camera Section, only when it needs attention (missing, approval, errors)
                        if extensionManager.needsAttention {
                            Divider()
                                .padding(.vertical, 8)

                            VirtualCameraSection(extensionManager: extensionManager)
                                .padding(.horizontal)
                        }

                        Spacer()
                            .frame(height: 16)
                    }
                }

                Divider()

                // Bottom controls (fixed at bottom)
                HStack {
                    Button(action: {
                        cameraManager.resetAdjustments()
                    }) {
                        Label("Reset All", systemImage: "arrow.counterclockwise")
                    }
                    .buttonStyle(.bordered)

                    Spacer()

                    Toggle("Launch at Login", isOn: $launchAtLogin)
                        .toggleStyle(.checkbox)
                        .font(.caption)
                        .onChange(of: launchAtLogin) { _, newValue in
                            do {
                                if newValue {
                                    try SMAppService.mainApp.register()
                                } else {
                                    try SMAppService.mainApp.unregister()
                                }
                            } catch {
                                launchAtLogin = !newValue
                            }
                        }

                    Spacer()

                    // Camera status indicator
                    HStack(spacing: 4) {
                        Circle()
                            .fill(cameraManager.isRunning ? Color.green : Color.red)
                            .frame(width: 8, height: 8)
                        Text(cameraManager.isRunning ? "Active" : "Standby")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                .padding()

                // Credits
                CreditsView()
            } else {
                // Permission denied view
                VStack(spacing: 16) {
                    Image(systemName: "camera.fill")
                        .font(.system(size: 48))
                        .foregroundColor(.secondary)

                    Text("Camera Access Required")
                        .font(.headline)

                    Text("Please grant camera access in System Settings to use A CAM.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)

                    HStack {
                        Button("Open System Settings") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .buttonStyle(.borderedProminent)

                        Button("Check Again") {
                            Task { await cameraManager.refreshPermissionAndSources() }
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(32)
            }
        }
        .frame(width: 360, height: 700)
    }
}

/// Red recording dot that slowly pulses while streaming (static when Reduce Motion is on)
struct BreathingDot: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dimmed = false

    var body: some View {
        Circle()
            .fill(Color.red)
            .frame(width: 10, height: 10)
            .opacity(dimmed ? 0.3 : 1.0)
            .accessibilityLabel("Streaming")
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 1.0).repeatForever(autoreverses: true)) {
                    dimmed = true
                }
            }
    }
}

struct CameraPreviewView: View {
    let image: CGImage?

    var body: some View {
        if let image = image {
            Image(decorative: image, scale: 1.0)
                .resizable()
                .aspectRatio(contentMode: .fit)
        } else {
            ZStack {
                Color.black
                ProgressView()
                    .progressViewStyle(.circular)
            }
        }
    }
}

struct CropOverlayView: View {
    @ObservedObject var cameraManager: CameraManager

    private enum DragMode {
        case move
        case resize(CropRegion.Edges)
    }
    @State private var dragMode: DragMode?
    @State private var dragStartRegion = CropRegion.full

    // How close (in points) a drag has to start to an edge to grab it
    private let edgeTolerance: CGFloat = 10
    private let handleSize: CGFloat = 8

    var body: some View {
        GeometryReader { geometry in
            let region = cameraManager.cropRegion
            let rect = CGRect(
                x: region.x * geometry.size.width,
                y: region.y * geometry.size.height,
                width: region.width * geometry.size.width,
                height: region.height * geometry.size.height
            )

            ZStack {
                // Boundary frame
                Rectangle()
                    .strokeBorder(Color.white, lineWidth: 2)
                    .frame(width: rect.width, height: rect.height)
                    .position(x: rect.midX, y: rect.midY)

                // Corner handles
                ForEach(Array([
                    CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                    CGPoint(x: rect.minX, y: rect.maxY), CGPoint(x: rect.maxX, y: rect.maxY)
                ].enumerated()), id: \.offset) { _, corner in
                    Rectangle()
                        .fill(Color.white)
                        .frame(width: handleSize, height: handleSize)
                        .position(
                            x: min(max(corner.x, handleSize / 2), geometry.size.width - handleSize / 2),
                            y: min(max(corner.y, handleSize / 2), geometry.size.height - handleSize / 2)
                        )
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { value in
                        if dragMode == nil {
                            dragStartRegion = cameraManager.cropRegion
                            dragMode = mode(at: value.startLocation, in: rect)
                        }
                        let dx = value.translation.width / geometry.size.width
                        let dy = value.translation.height / geometry.size.height
                        switch dragMode {
                        case .move:
                            cameraManager.cropRegion = dragStartRegion.moved(dx: dx, dy: dy)
                        case .resize(let edges):
                            cameraManager.cropRegion = dragStartRegion.resized(edges, dx: dx, dy: dy)
                        case nil:
                            break
                        }
                    }
                    .onEnded { _ in
                        dragMode = nil
                    }
            )
        }
    }

    /// Near an edge or corner resizes, inside moves, outside does nothing
    private func mode(at point: CGPoint, in rect: CGRect) -> DragMode? {
        guard rect.insetBy(dx: -edgeTolerance, dy: -edgeTolerance).contains(point) else { return nil }
        var edges: CropRegion.Edges = []
        if abs(point.x - rect.minX) <= edgeTolerance { edges.insert(.left) }
        if abs(point.x - rect.maxX) <= edgeTolerance { edges.insert(.right) }
        if abs(point.y - rect.minY) <= edgeTolerance { edges.insert(.top) }
        if abs(point.y - rect.maxY) <= edgeTolerance { edges.insert(.bottom) }
        // A tiny box can be within tolerance of both opposite edges; prefer the nearer one
        if edges.contains([.left, .right]) {
            edges.remove(abs(point.x - rect.minX) < abs(point.x - rect.maxX) ? .right : .left)
        }
        if edges.contains([.top, .bottom]) {
            edges.remove(abs(point.y - rect.minY) < abs(point.y - rect.maxY) ? .bottom : .top)
        }
        return edges.isEmpty ? .move : .resize(edges)
    }
}

/// Snap the boundary to a common aspect ratio
struct CropPresetsRow: View {
    @ObservedObject var cameraManager: CameraManager

    private let presets: [(label: String, aspect: Double)] = [
        ("1:1", 1.0),
        ("16:9", 16.0 / 9.0),
        ("9:16", 9.0 / 16.0)
    ]

    var body: some View {
        HStack {
            Image(systemName: "crop")
                .frame(width: 20)
                .foregroundColor(.secondary)
            Text("Crop")
                .font(.caption)
            Spacer()
            ForEach(presets, id: \.label) { preset in
                Button(preset.label) {
                    cameraManager.cropRegion = cameraManager.cropRegion.withAspect(preset.aspect, frameAspect: cameraManager.sourceAspect)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }
}

/// Face blur switch, with the mask's sliders shown while it is on
struct FaceBlurRow: View {
    @ObservedObject var cameraManager: CameraManager

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            toggleRow

            if cameraManager.blurFaces {
                AdjustmentSlider(title: "Strength", value: $cameraManager.faceMask.strength,
                                 range: FaceMaskSettings.strengthRange, icon: "drop.halffull")
                AdjustmentSlider(title: "Size", value: $cameraManager.faceMask.size,
                                 range: FaceMaskSettings.sizeRange, icon: "arrow.up.left.and.arrow.down.right")
                AdjustmentSlider(title: "Feather", value: $cameraManager.faceMask.feather,
                                 range: FaceMaskSettings.featherRange, icon: "circle.dotted")
                AdjustmentSlider(title: "Transition", value: $cameraManager.faceMask.transition,
                                 range: FaceMaskSettings.transitionRange, icon: "timer")
            }
        }
    }

    private var toggleRow: some View {
        HStack {
            Image(systemName: "face.dashed")
                .frame(width: 20)
                .foregroundColor(.secondary)
            Text("Blur Faces")
                .font(.caption)
            Spacer()
            Toggle("Blur Faces", isOn: $cameraManager.blurFaces)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
    }
}

/// Background blur switch, with its strength slider shown while it is on
struct BackgroundBlurRow: View {
    @ObservedObject var cameraManager: CameraManager

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "person.and.background.dotted")
                    .frame(width: 20)
                    .foregroundColor(.secondary)
                Text("Blur Background")
                    .font(.caption)
                Spacer()
                Toggle("Blur Background", isOn: $cameraManager.blurBackground)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }

            if cameraManager.blurBackground {
                AdjustmentSlider(title: "Strength", value: $cameraManager.backgroundStrength,
                                 range: BackgroundBlur.strengthRange, icon: "drop.halffull")
            }
        }
    }
}

struct AdjustmentsSection: View {
    @ObservedObject var cameraManager: CameraManager

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Adjustments")
                .font(.subheadline)
                .fontWeight(.semibold)

            // Low-light controls first
            AdjustmentSlider(
                title: "Exposure",
                value: $cameraManager.exposure,
                range: -2.0...2.0,
                icon: "plusminus.circle"
            )

            AdjustmentSlider(
                title: "Shadows",
                value: $cameraManager.shadows,
                range: 0.0...1.0,
                icon: "moon.fill"
            )

            AdjustmentSlider(
                title: "Noise Reduction",
                value: $cameraManager.noiseReduction,
                range: 0.0...1.0,
                icon: "aqi.low"
            )

            AdjustmentSlider(
                title: "Contrast",
                value: $cameraManager.contrast,
                range: CameraManager.contrastRange,
                icon: "circle.lefthalf.filled"
            )

            AdjustmentSlider(
                title: "Saturation",
                value: $cameraManager.saturation,
                range: CameraManager.saturationRange,
                icon: "drop.fill"
            )

            AdjustmentSlider(
                title: "Temperature",
                value: $cameraManager.temperature,
                range: CameraManager.temperatureRange,
                icon: "thermometer"
            )
        }
    }
}

struct AdjustmentSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let icon: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: icon)
                    .frame(width: 20)
                    .foregroundColor(.secondary)
                Text(title)
                    .font(.caption)
                Spacer()
                Text(String(format: "%.2f", value))
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .monospacedDigit()
            }
            Slider(value: $value, in: range)
        }
    }
}

struct VirtualCameraSection: View {
    @ObservedObject var extensionManager: ExtensionManager

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Virtual Camera")
                .font(.subheadline)
                .fontWeight(.semibold)

            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Celluloid Camera")
                        .font(.caption)
                    Text(extensionManager.extensionStatus)
                        .font(.caption2)
                        .foregroundColor(statusColor)
                }

                Spacer()

                if extensionManager.isInstalled {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(.green)
                        Button("Update") {
                            extensionManager.activateExtension()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                } else if extensionManager.needsCameraExtensionEnabled {
                    Button("Enable in Settings") {
                        extensionManager.openCameraExtensionSettings()
                    }
                    .buttonStyle(.borderedProminent)
                } else if extensionManager.needsApproval {
                    Button("Open Settings") {
                        extensionManager.openCameraExtensionSettings()
                    }
                    .buttonStyle(.borderedProminent)
                } else {
                    HStack(spacing: 8) {
                        Button("Install") {
                            extensionManager.activateExtension()
                        }
                        .buttonStyle(.borderedProminent)

                        Button(action: {
                            extensionManager.checkForVirtualCamera()
                        }) {
                            Image(systemName: "arrow.clockwise")
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
            .padding()
            .background(Color.secondary.opacity(0.1))
            .cornerRadius(8)

            // Help text based on state
            helpText
        }
    }

    private var statusColor: Color {
        if extensionManager.errorMessage != nil {
            return .red
        } else if extensionManager.isInstalled {
            return .green
        } else if extensionManager.needsCameraExtensionEnabled {
            return .orange
        } else {
            return .secondary
        }
    }

    @ViewBuilder
    private var helpText: some View {
        if extensionManager.needsCameraExtensionEnabled {
            VStack(alignment: .leading, spacing: 4) {
                Text("Extension installed but needs to be enabled:")
                    .font(.caption2)
                    .foregroundColor(.orange)
                Text("System Settings → General → Login Items & Extensions → Camera Extensions → Enable Celluloid")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        } else if extensionManager.needsApproval {
            Text("Click Open Settings, then enable Celluloid under Camera Extensions.")
                .font(.caption2)
                .foregroundColor(.orange)
        } else if !extensionManager.isInstalled {
            Text("Click Install to enable virtual camera. App must be in /Applications folder.")
                .font(.caption2)
                .foregroundColor(.secondary)
        } else {
            Text("Select 'Celluloid Camera' in Zoom, FaceTime, or other video apps.")
                .font(.caption2)
                .foregroundColor(.secondary)
        }
    }
}

struct ExtensionWarningBanner: View {
    @ObservedObject var extensionManager: ExtensionManager

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.orange)

            Text("Virtual camera needs to be enabled")
                .font(.caption)
                .fontWeight(.medium)

            Spacer()

            Button("Enable") {
                extensionManager.openCameraExtensionSettings()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(10)
        .background(Color.orange.opacity(0.15))
    }
}

import AVFoundation

struct CreditsView: View {
    var body: some View {
        VStack(spacing: 6) {
            Divider()

            HStack(spacing: 4) {
                Text("Made with")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                Image(systemName: "heart.fill")
                    .font(.caption2)
                    .foregroundColor(.red)
                Text("in California by Jake Spurlock")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }

            HStack(spacing: 16) {
                Link(destination: URL(string: "https://twitter.com/whyisjake")!) {
                    Image(systemName: "at")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Link(destination: URL(string: "https://github.com/whyisjake")!) {
                    Image(systemName: "chevron.left.forwardslash.chevron.right")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Link(destination: URL(string: "https://www.linkedin.com/in/jakespurlock")!) {
                    Image(systemName: "person.crop.square")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Link(destination: URL(string: "https://jakespurlock.com")!) {
                    Image(systemName: "globe")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
        }
        .padding(.bottom, 8)
    }
}

#Preview {
    ContentView()
        .environmentObject(CameraManager())
}

/// GoPro digital lens, the same three choices over Wi-Fi and USB
private struct GoProLensPicker: View {
    @ObservedObject var cameraManager: CameraManager

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Picker("Lens", selection: Binding(
                get: { cameraManager.goProLens },
                set: { cameraManager.setGoProLens($0) }
            )) {
                ForEach(GoProLens.allCases) { lens in
                    Text(lens.title).tag(lens)
                }
            }
            .pickerStyle(.segmented)
            // USB has no status line of its own, so show lens feedback here
            if cameraManager.selectedSource != .goProWiFi && !cameraManager.goProStatus.isEmpty {
                Text(cameraManager.goProStatus)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
    }
}

/// Wi-Fi network the GoPro joins, picked from networks both it and this Mac know (no free typing);
/// the password goes straight to the Keychain and the field clears
private struct GoProWiFiFields: View {
    @ObservedObject var cameraManager: CameraManager
    @State private var password = ""
    private static let findNetworksTag = "\u{0}find-networks"

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Picker("Wi-Fi", selection: Binding(
                    get: { cameraManager.goProSSID },
                    set: { choice in
                        // Searching is an action in the menu, not a network
                        if choice == Self.findNetworksTag {
                            cameraManager.scanGoProNetworks()
                        } else {
                            cameraManager.chooseGoProNetwork(choice)
                        }
                    }
                )) {
                    if cameraManager.goProSSID.isEmpty {
                        Text("Choose…").tag("")
                    }
                    // Keep the saved choice visible until a scan says otherwise
                    if !cameraManager.goProSSID.isEmpty && !cameraManager.goProNetworks.contains(cameraManager.goProSSID) {
                        Text(cameraManager.goProSSID).tag(cameraManager.goProSSID)
                    }
                    ForEach(cameraManager.goProNetworks, id: \.self) { ssid in
                        Text(ssid).tag(ssid)
                    }
                    Divider()
                    Text("Find Networks Again").tag(Self.findNetworksTag)
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: .infinity)
                .disabled(cameraManager.isScanningGoPro)
            }
            // Only there when a password is actually needed
            if cameraManager.goProNeedsPassword {
                SecureField("Password for \(cameraManager.goProSSID)", text: $password)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        cameraManager.setGoProPassword(password)
                        password = ""
                    }
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
            // One status line: the dot says whether video is arriving, the text says what is happening.
            // Frames arriving are the truth; the helper's last step can lag behind them.
            HStack(spacing: 6) {
                Circle()
                    .fill(cameraManager.networkSourceConnected ? Color.green : Color.orange)
                    .frame(width: 8, height: 8)
                Text(cameraManager.networkSourceConnected ? "Streaming"
                     : (cameraManager.goProStatus.isEmpty ? "Not connected" : cameraManager.goProStatus))
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: cameraManager.goProNeedsPassword)
        .onAppear {
            // Nothing chosen yet: ask the camera right away
            if cameraManager.goProSSID.isEmpty { cameraManager.scanGoProNetworks() }
        }
    }
}
