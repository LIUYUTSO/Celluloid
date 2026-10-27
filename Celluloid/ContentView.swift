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
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        VStack(spacing: 0) {
            // Header (fixed at top)
            HStack {
                Text("Celluloid")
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
                Button(action: {
                    NSApplication.shared.terminate(nil)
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
                        // Camera Preview with Crop Overlay (mirrored like a mirror)
                        ZStack {
                            CameraPreviewView(image: cameraManager.currentFrame)
                                .scaleEffect(x: -1, y: 1)
                            
                            CropOverlayView(cameraManager: cameraManager)
                                .scaleEffect(x: -1, y: 1)
                        }
                        // Outside the mirrored layers so the dot stays top-left
                        .overlay(alignment: .topLeading) {
                            if cameraManager.isStreaming {
                                BreathingDot()
                                    .padding(8)
                            }
                        }
                        .frame(width: 320, height: 180)
                        .cornerRadius(8)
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

                            Button(action: {
                                outputWindow.toggle(cameraManager: cameraManager)
                            }) {
                                Label(
                                    outputWindow.isOpen ? "Close Pop Out" : "Pop Out",
                                    systemImage: outputWindow.isOpen ? "pip.exit" : "pip.enter"
                                )
                            }
                            .buttonStyle(.bordered)
                        }
                        .padding(.bottom, 8)

                        // Crop presets (below video, above camera selector)
                        CropPresetsRow(cameraManager: cameraManager)
                            .padding(.horizontal)
                            .padding(.bottom, 8)

                        // Camera selector
                        if cameraManager.availableCameras.count > 1 {
                            Picker("Camera", selection: Binding(
                                get: { cameraManager.selectedCamera },
                                set: { if let device = $0 { cameraManager.switchCamera(to: device) } }
                            )) {
                                ForEach(cameraManager.availableCameras, id: \.uniqueID) { camera in
                                    Text(camera.localizedName).tag(camera as AVCaptureDevice?)
                                }
                            }
                            .pickerStyle(.menu)
                            .padding(.horizontal)
                        }

                        Divider()
                            .padding(.vertical, 8)

                        // Adjustments Section
                        AdjustmentsSection(cameraManager: cameraManager)
                            .padding(.horizontal)

                        Divider()
                            .padding(.vertical, 8)

                        // Filters Section
                        FiltersSection(cameraManager: cameraManager)
                            .padding(.horizontal)

                        Divider()
                            .padding(.vertical, 8)

                        // LUT Section
                        LUTSection(cameraManager: cameraManager)
                            .padding(.horizontal)

                        // Virtual Camera Section (always show for visibility)
                        Divider()
                            .padding(.vertical, 8)

                        VirtualCameraSection(extensionManager: extensionManager)
                            .padding(.horizontal)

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

                    Text("Please grant camera access in System Settings to use Celluloid.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)

                    Button("Open System Settings") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .buttonStyle(.borderedProminent)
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
    // The preview and output frame are 16:9
    private let frameAspect = Double(CelluloidShared.width) / Double(CelluloidShared.height)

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
                    cameraManager.cropRegion = cameraManager.cropRegion.withAspect(preset.aspect, frameAspect: frameAspect)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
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

            AdjustmentSlider(
                title: "Brightness",
                value: $cameraManager.brightness,
                range: -1.0...1.0,
                icon: "sun.max"
            )

            AdjustmentSlider(
                title: "Contrast",
                value: $cameraManager.contrast,
                range: 0.25...4.0,
                icon: "circle.lefthalf.filled"
            )

            AdjustmentSlider(
                title: "Saturation",
                value: $cameraManager.saturation,
                range: 0.0...2.0,
                icon: "drop.fill"
            )

            AdjustmentSlider(
                title: "Exposure",
                value: $cameraManager.exposure,
                range: -2.0...2.0,
                icon: "plusminus.circle"
            )

            AdjustmentSlider(
                title: "Temperature",
                value: $cameraManager.temperature,
                range: 2000...10000,
                icon: "thermometer"
            )

            AdjustmentSlider(
                title: "Sharpness",
                value: $cameraManager.sharpness,
                range: 0.0...2.0,
                icon: "triangle"
            )

            AdjustmentSlider(
                title: "Vignette",
                value: $cameraManager.vignette,
                range: 0.0...1.0,
                icon: "circle.dashed"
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

struct FiltersSection: View {
    @ObservedObject var cameraManager: CameraManager

    let columns = [
        GridItem(.adaptive(minimum: 70))
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Filters")
                .font(.subheadline)
                .fontWeight(.semibold)

            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(CameraManager.FilterType.allCases) { filter in
                    FilterButton(
                        filter: filter,
                        isSelected: cameraManager.selectedFilter == filter
                    ) {
                        cameraManager.selectedFilter = filter
                    }
                }
            }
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
        if extensionManager.isInstalled {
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

struct LUTSection: View {
    @ObservedObject var cameraManager: CameraManager

    // List of common photography/film acronyms that should remain uppercase in LUT preset names.
    // Add to this list any acronyms that are expected to appear in LUT file names and should not be capitalized as regular words.
    private let acronyms = ["CCD", "HD", "II", "BW"]

    private func formatLUTName(_ name: String) -> String {
        let words = name.replacingOccurrences(of: "_", with: " ").components(separatedBy: " ")
        return words.map { word in
            let upper = word.uppercased()
            if acronyms.contains(upper) {
                return upper
            }
            return word.capitalized
        }.joined(separator: " ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Film LUTs")
                .font(.subheadline)
                .fontWeight(.semibold)

            Picker("LUT", selection: Binding(
                get: { cameraManager.selectedLUT ?? "None" },
                set: { cameraManager.selectedLUT = $0 == "None" ? nil : $0 }
            )) {
                Text("None").tag("None")
                ForEach(cameraManager.availableLUTs) { lut in
                    Text(formatLUTName(lut.name))
                        .tag(lut.name)
                }
            }
            .pickerStyle(.menu)
        }
    }
}

struct FilterButton: View {
    let filter: CameraManager.FilterType
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(filter.rawValue)
                .font(.caption)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .background(isSelected ? Color.accentColor : Color.secondary.opacity(0.2))
                .foregroundColor(isSelected ? .white : .primary)
                .cornerRadius(6)
        }
        .buttonStyle(.plain)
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
