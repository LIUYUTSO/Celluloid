//
//  CameraManager.swift
//  Celluloid
//
//  Created by Jake Spurlock on 12/11/25.
//

@preconcurrency import AVFoundation
import CoreImage
import SwiftUI
import Combine
import os.log
import CoreMediaIO
import Metal

private let logger = Logger(subsystem: "com.jakespurlock.Celluloid", category: "CameraManager")

// Shared constants for frame format
extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}

struct CelluloidShared {
    static let width = 1280
    static let height = 720
}

/// The panel shows the preview at 320×180 points, so this is every pixel a Retina screen can show
private let previewPixelSize = CGSize(width: 640, height: 360)

class CameraManager: NSObject, ObservableObject {
    @MainActor let previewFeed = FrameFeed()
    // Rendered output (filters + crop), only fed while the pop-out window is open
    @MainActor let outputFeed = FrameFeed()
    @MainActor @Published var isRunning = false
    @MainActor @Published var permissionGranted = false
    @MainActor @Published var availableCameras: [AVCaptureDevice] = []
    @MainActor @Published private(set) var selectedSource: VideoSource?

    /// A Mac camera, a DroidCam phone streaming MJPEG, or a GoPro livestreaming over Wi-Fi
    enum VideoSource: Hashable {
        case camera(uniqueID: String)
        case droidCam
        case goProWiFi

        /// Stable key for persisting the selection and per-source rotation
        var settingsID: String {
            switch self {
            case .camera(let uniqueID): return "camera:\(uniqueID)"
            case .droidCam: return "droidcam"
            case .goProWiFi: return "gopro-wifi"
            }
        }

        init?(settingsID: String) {
            if settingsID == "droidcam" {
                self = .droidCam
            } else if settingsID == "gopro-wifi" {
                self = .goProWiFi
            } else if settingsID.hasPrefix("camera:") {
                self = .camera(uniqueID: String(settingsID.dropFirst("camera:".count)))
            } else {
                return nil
            }
        }
    }

    @MainActor var selectedCamera: AVCaptureDevice? {
        guard case .camera(let uniqueID) = selectedSource else { return nil }
        return availableCameras.first { $0.uniqueID == uniqueID }
    }

    @MainActor var hasUsableVideoSource: Bool {
        switch selectedSource {
        case .camera:
            return selectedCamera != nil
        case .droidCam, .goProWiFi:
            return true
        case nil:
            return false
        }
    }

    // DroidCam address as typed (IP:port), persisted
    @MainActor @Published var droidCamAddress = "10.0.0.109:4747" {
        didSet { UserDefaults.standard.set(droidCamAddress, forKey: SettingsKey.droidCamAddress) }
    }
    // GoPro over Wi-Fi: the network the camera joins (password lives in the Keychain)
    @MainActor @Published var goProSSID = "" {
        didSet { UserDefaults.standard.set(goProSSID, forKey: SettingsKey.goProSSID) }
    }
    @MainActor @Published private(set) var goProStatus = ""
    // Networks both the GoPro and this Mac know; the only ones the camera may be sent to
    @MainActor @Published private(set) var goProNetworks: [String] = []
    @MainActor @Published private(set) var isScanningGoPro = false
    /// No saved password for the chosen network, or the camera could not join with it
    @MainActor @Published private(set) var goProNeedsPassword = false
    /// GoPro digital lens, for the Wi-Fi livestream and for a GoPro webcam on USB
    @MainActor @Published private(set) var goProLens: GoProLens = .wide
    @MainActor @Published private(set) var networkSourceConnected = false
    private var networkClient: NetworkFrameClient?  // Only touched on sessionQueue

    // Clockwise rotation of the current source (0, 90, 180, 270), remembered per source
    @MainActor @Published private(set) var rotation = 0 {
        didSet {
            let rotation = rotation
            frameSettings.withLock { $0.rotation = rotation }
        }
    }
    @MainActor private var sourceRotations: [String: Int] = [:]

    // Width / height of the (rotated) source frame, so the preview and crop presets match it
    @MainActor @Published private(set) var sourceAspect = Double(CelluloidShared.width) / Double(CelluloidShared.height)

    // Whether processed frames are sent to the virtual camera. Only changed by the user.
    @MainActor @Published var isStreaming = false {
        didSet {
            // Black out the virtual camera before the session can stop, so it doesn't freeze on the last frame
            if oldValue && !isStreaming {
                sendBlackFrame()
                disconnectSink()
            } else if !oldValue && isStreaming {
                connectToSinkStream()
            }
            updateCameraState()
        }
    }

    // Spy mode: keep the camera running and record the preview whenever it changes
    @MainActor @Published var spyMode = false {
        didSet {
            if !spyMode {
                SpyRecorder.shared.reset()
            }
            updateCameraState()
        }
    }

    // Track what's requesting the camera
    @MainActor private var previewWindowIsOpen = false
    @MainActor private var outputWindowIsOpen = false
    @MainActor private var externalAppIsStreaming = false

    // Slider ranges, kept narrow around the defaults so small moves stay subtle
    static let contrastRange: ClosedRange<Double> = 0.9...1.1
    static let saturationRange: ClosedRange<Double> = 0.7...1.3
    static let temperatureRange: ClosedRange<Double> = 4500...8000

    // Adjustment controls (persisted with debouncing for slider drags)
    @MainActor @Published var contrast: Double = 1.0 {    // contrastRange
        didSet { saveSettingsDebounced() }
    }
    @MainActor @Published var saturation: Double = 1.0 {  // saturationRange
        didSet { saveSettingsDebounced() }
    }
    @MainActor @Published var exposure: Double = 0.0 {    // -2.0 to 2.0
        didSet { saveSettingsDebounced() }
    }
    @MainActor @Published var temperature: Double = 6500 { // temperatureRange (Kelvin)
        didSet { saveSettingsDebounced() }
    }
    // Lifts dark areas while leaving highlights alone, for low light
    @MainActor @Published var shadows: Double = 0.0 {      // 0.0 to 1.0
        didSet { saveSettingsDebounced() }
    }
    @MainActor @Published var noiseReduction: Double = 0.0 { // 0.0 (off) to 1.0
        didSet { saveSettingsDebounced() }
    }

    // Privacy mask over every detected face. Reset All leaves it alone so it can't uncover a face.
    @MainActor @Published var blurFaces = false {
        didSet {
            let blurFaces = blurFaces
            frameSettings.withLock { $0.blurFaces = blurFaces }
            saveSettingsDebounced()
        }
    }
    @MainActor @Published var faceMask = FaceMaskSettings() {
        didSet {
            let faceMask = faceMask
            frameSettings.withLock { $0.faceMask = faceMask }
            saveSettingsDebounced()
        }
    }

    // Keeps people sharp and hides the room. Like blurFaces, Reset All leaves the switch alone
    @MainActor @Published var blurBackground = false {
        didSet {
            let blurBackground = blurBackground
            frameSettings.withLock { $0.blurBackground = blurBackground }
            saveSettingsDebounced()
        }
    }
    @MainActor @Published var backgroundStrength = BackgroundBlur.defaultStrength {
        didSet {
            let backgroundStrength = backgroundStrength
            frameSettings.withLock { $0.backgroundStrength = backgroundStrength }
            saveSettingsDebounced()
        }
    }

    // Copies of the settings read on the frame queue, before hopping to the main actor
    private let frameSettings = OSAllocatedUnfairLock(initialState: (
        rotation: 0, blurFaces: false, faceMask: FaceMaskSettings(),
        blurBackground: false, backgroundStrength: BackgroundBlur.defaultStrength))
    private let faceMasker = FaceMasker()
    private let backgroundBlur = BackgroundBlur()

    // Output boundary, dragged in the preview (persisted with debouncing)
    @MainActor @Published var cropRegion: CropRegion = .full {
        didSet { saveSettingsDebounced() }
    }

    // UserDefaults keys
    private enum SettingsKey {
        static let contrast = "celluloid.contrast"
        static let saturation = "celluloid.saturation"
        static let exposure = "celluloid.exposure"
        static let temperature = "celluloid.temperature"
        static let shadows = "celluloid.shadows"
        static let noiseReduction = "celluloid.noiseReduction"
        static let selectedSource = "celluloid.selectedSource"
        static let droidCamAddress = "celluloid.droidCamAddress"
        static let goProSSID = "celluloid.goProSSID"
        static let goProLens = "celluloid.goProLens"
        static let sourceRotations = "celluloid.sourceRotations"
        static let cropRegion = "celluloid.cropRegion"
        static let blurFaces = "celluloid.blurFaces"
        static let faceMask = "celluloid.faceMask"
        static let faceMaskBottom = "celluloid.faceMask.bottom"
        static let blurBackground = "celluloid.blurBackground"
        static let backgroundStrength = "celluloid.backgroundStrength"
    }

    // Flag to prevent saving while loading
    private var isLoadingSettings = false

    // Debounce timer for saving settings during drag operations
    private var saveSettingsWorkItem: DispatchWorkItem?

    private let captureSession = AVCaptureSession()
    private let videoOutput = AVCaptureVideoDataOutput()
    private let sessionQueue = DispatchQueue(label: "com.celluloid.sessionQueue")

    // Metal-backed CIContext for GPU-accelerated rendering
    private let metalDevice: MTLDevice?
    private let context: CIContext

    // Reused buffers by "width×height": output, preview and shared frames each have their own size
    @MainActor private var pixelBufferPools: [String: CVPixelBufferPool] = [:]

    // Trial, off by default: send to OBS's installed virtual camera instead of Celluloid's. The installed
    // Celluloid extension asks for frames thousands of times a second, and replacing it needs a paid signature.
    // Turn on with: defaults write <bundle id> celluloid.useOBSCamera -bool YES
    private let useOBSCamera = UserDefaults.standard.bool(forKey: "celluloid.useOBSCamera")
    private var virtualCameraName: String { useOBSCamera ? "OBS Virtual Camera" : "Celluloid" }
    private var sinkStreamName: String { useOBSCamera ? "Sink" : "Input" }

    // CoreMediaIO sink stream for sending frames to the camera extension
    private var sinkStreamID: CMIOStreamID = 0
    private var sinkDeviceID: CMIODeviceID = 0
    private var sinkQueue: CMSimpleQueue?
    private var isConnectedToSinkStream = false
    private var readyToEnqueue = false
    private let sinkConnectionQueue = DispatchQueue(label: "com.celluloid.sinkConnection")


    // Darwin notification names (must match extension)
    private static let streamStartedNotification = "com.celluloid.streamStarted" as CFString
    private static let streamStoppedNotification = "com.celluloid.streamStopped" as CFString

    override init() {
        // Initialize Metal device and CIContext before super.init()
        if let device = MTLCreateSystemDefaultDevice() {
            self.metalDevice = device
            self.context = CIContext(mtlDevice: device, options: [
                .cacheIntermediates: false,  // Reduce memory usage
                .priorityRequestLow: false   // Use high priority for real-time
            ])
            logger.info("Initialized Metal-backed CIContext with device: \(device.name)")
        } else {
            self.metalDevice = nil
            self.context = CIContext()
            logger.warning("Metal not available, falling back to CPU-based CIContext")
        }

        super.init()

        Task { @MainActor in
            loadSettings()
            await checkPermission()
            loadAvailableCameras()
            setupDarwinNotifications()
            // Camera starts OFF - will turn on when external app starts streaming
        }
    }

    private func makePixelBufferPool(width: Int, height: Int) -> CVPixelBufferPool? {
        let poolAttributes: [CFString: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey: 3  // Keep 3 buffers in pool
        ]

        let pixelBufferAttributes: [CFString: Any] = [
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,  // IOSurface-backed for zero-copy
            kCVPixelBufferMetalCompatibilityKey: true  // Metal compatible
        ]

        var pool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(
            kCFAllocatorDefault,
            poolAttributes as CFDictionary,
            pixelBufferAttributes as CFDictionary,
            &pool
        )

        if status == kCVReturnSuccess {
            logger.info("Created CVPixelBufferPool with IOSurface-backed, Metal-compatible buffers")
        } else {
            logger.error("Failed to create CVPixelBufferPool: \(status)")
        }
        return pool
    }

    // MARK: - Settings Persistence

    @MainActor
    private func loadSettings() {
        isLoadingSettings = true
        defer { isLoadingSettings = false }

        let defaults = UserDefaults.standard

        if defaults.object(forKey: SettingsKey.contrast) != nil {
            // Clamp values saved before the ranges were narrowed
            contrast = defaults.double(forKey: SettingsKey.contrast).clamped(to: Self.contrastRange)
        }
        if defaults.object(forKey: SettingsKey.saturation) != nil {
            saturation = defaults.double(forKey: SettingsKey.saturation).clamped(to: Self.saturationRange)
        }
        if defaults.object(forKey: SettingsKey.exposure) != nil {
            exposure = defaults.double(forKey: SettingsKey.exposure)
        }
        if defaults.object(forKey: SettingsKey.temperature) != nil {
            temperature = defaults.double(forKey: SettingsKey.temperature).clamped(to: Self.temperatureRange)
        }
        if defaults.object(forKey: SettingsKey.shadows) != nil {
            shadows = defaults.double(forKey: SettingsKey.shadows)
        }
        if defaults.object(forKey: SettingsKey.noiseReduction) != nil {
            noiseReduction = defaults.double(forKey: SettingsKey.noiseReduction)
        }
        blurFaces = defaults.bool(forKey: SettingsKey.blurFaces)
        blurBackground = defaults.bool(forKey: SettingsKey.blurBackground)
        if defaults.object(forKey: SettingsKey.backgroundStrength) != nil {
            backgroundStrength = defaults.double(forKey: SettingsKey.backgroundStrength)
                .clamped(to: BackgroundBlur.strengthRange)
        }
        if let values = defaults.array(forKey: SettingsKey.faceMask) as? [Double], values.count >= 3 {
            faceMask = FaceMaskSettings(
                strength: values[0].clamped(to: FaceMaskSettings.strengthRange),
                size: values[1].clamped(to: FaceMaskSettings.sizeRange),
                feather: values[2].clamped(to: FaceMaskSettings.featherRange))
        }
        if defaults.object(forKey: SettingsKey.faceMaskBottom) != nil {
            faceMask.bottom = defaults.double(forKey: SettingsKey.faceMaskBottom)
                .clamped(to: FaceMaskSettings.bottomRange)
        }
        if let values = defaults.array(forKey: SettingsKey.cropRegion) as? [Double], values.count == 4 {
            cropRegion = CropRegion(x: values[0], y: values[1], width: values[2], height: values[3])
        }
        if let address = defaults.string(forKey: SettingsKey.droidCamAddress) {
            droidCamAddress = address
        }
        if let ssid = defaults.string(forKey: SettingsKey.goProSSID) {
            goProSSID = ssid
        }
        if let lens = GoProLens(rawValue: defaults.integer(forKey: SettingsKey.goProLens)) {
            goProLens = lens
        }
        if let rotations = defaults.dictionary(forKey: SettingsKey.sourceRotations) as? [String: Int] {
            sourceRotations = rotations
        }
    }

    @MainActor
    private func saveSettings() {
        guard !isLoadingSettings else { return }

        let defaults = UserDefaults.standard
        defaults.set(contrast, forKey: SettingsKey.contrast)
        defaults.set(saturation, forKey: SettingsKey.saturation)
        defaults.set(exposure, forKey: SettingsKey.exposure)
        defaults.set(temperature, forKey: SettingsKey.temperature)
        defaults.set(shadows, forKey: SettingsKey.shadows)
        defaults.set(noiseReduction, forKey: SettingsKey.noiseReduction)
        defaults.set(blurFaces, forKey: SettingsKey.blurFaces)
        defaults.set(blurBackground, forKey: SettingsKey.blurBackground)
        defaults.set(backgroundStrength, forKey: SettingsKey.backgroundStrength)
        defaults.set([faceMask.strength, faceMask.size, faceMask.feather], forKey: SettingsKey.faceMask)
        defaults.set(faceMask.bottom, forKey: SettingsKey.faceMaskBottom)
        defaults.set([cropRegion.x, cropRegion.y, cropRegion.width, cropRegion.height], forKey: SettingsKey.cropRegion)
    }

    /// Debounced version of saveSettings for high-frequency updates (like drag gestures)
    @MainActor
    private func saveSettingsDebounced() {
        guard !isLoadingSettings else { return }

        // Cancel any pending save
        saveSettingsWorkItem?.cancel()

        // Schedule a new save after 200ms of inactivity
        let workItem = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                self?.saveSettings()
            }
        }
        saveSettingsWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: workItem)
    }

    @MainActor
    private func setupDarwinNotifications() {
        let notifyCenter = CFNotificationCenterGetDarwinNotifyCenter()

        // Listen for stream started (external app like Photo Booth selected Celluloid Camera)
        CFNotificationCenterAddObserver(
            notifyCenter,
            Unmanaged.passUnretained(self).toOpaque(),
            { (center, observer, name, object, userInfo) in
                guard let observer = observer else { return }
                let manager = Unmanaged<CameraManager>.fromOpaque(observer).takeUnretainedValue()
                // Darwin notification: streamStarted received
                // Use DispatchQueue.main for more reliable background execution
                DispatchQueue.main.async {
                    Task { @MainActor in
                        let wasStreaming = manager.externalAppIsStreaming
                        let wasRunning = manager.isRunning
                        manager.externalAppIsStreaming = true
                        manager.updateCameraState()
                        logger.info("streamStarted: externalAppIsStreaming changed from \(wasStreaming) to \(manager.externalAppIsStreaming), isRunning changed from \(wasRunning) to \(manager.isRunning)")
                    }
                }
            },
            Self.streamStartedNotification,
            nil,
            .deliverImmediately
        )

        // Listen for stream stopped (external app stopped using Celluloid Camera)
        CFNotificationCenterAddObserver(
            notifyCenter,
            Unmanaged.passUnretained(self).toOpaque(),
            { (center, observer, name, object, userInfo) in
                guard let observer = observer else { return }
                let manager = Unmanaged<CameraManager>.fromOpaque(observer).takeUnretainedValue()
                logger.info("Darwin notification: streamStopped received")
                DispatchQueue.main.async {
                    Task { @MainActor in
                        logger.info("Processing streamStopped - externalAppIsStreaming was: \(manager.externalAppIsStreaming)")
                        manager.externalAppIsStreaming = false
                        manager.updateCameraState()
                    }
                }
            },
            Self.streamStoppedNotification,
            nil,
            .deliverImmediately
        )

        logger.info("Darwin notification observers registered")
    }

    @MainActor
    func checkPermission() async {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            permissionGranted = true
        case .notDetermined:
            permissionGranted = await AVCaptureDevice.requestAccess(for: .video)
        default:
            permissionGranted = false
        }
    }

    @MainActor
    func refreshPermissionAndSources() async {
        await checkPermission()
        guard permissionGranted else { return }
        loadAvailableCameras()
    }

    @MainActor
    func loadAvailableCameras() {
        let previousSource = selectedSource
        let discoverySession = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external],
            mediaType: .video,
            position: .unspecified
        )
        // Filter out our own virtual camera to prevent feedback loop
        availableCameras = discoverySession.devices.filter {
            // Never offer the camera we send to as a source
            !$0.localizedName.contains("Celluloid") && !$0.localizedName.contains(virtualCameraName)
        }

        let currentSourceIsAvailable: Bool
        switch selectedSource {
        case .camera(let uniqueID):
            currentSourceIsAvailable = availableCameras.contains { $0.uniqueID == uniqueID }
        case .droidCam, .goProWiFi:
            currentSourceIsAvailable = true
        case nil:
            currentSourceIsAvailable = false
        }

        let saved = UserDefaults.standard.string(forKey: SettingsKey.selectedSource).flatMap(VideoSource.init(settingsID:))
        let savedSourceIsAvailable: Bool
        switch saved {
        case .camera(let uniqueID):
            savedSourceIsAvailable = availableCameras.contains { $0.uniqueID == uniqueID }
        case .droidCam, .goProWiFi:
            savedSourceIsAvailable = true
        case nil:
            savedSourceIsAvailable = false
        }

        let preferred = currentSourceIsAvailable ? selectedSource : (savedSourceIsAvailable ? saved : nil)

        if let preferred {
            setSource(preferred)
        } else if let first = availableCameras.first {
            setSource(.camera(uniqueID: first.uniqueID))
        } else {
            selectedSource = nil
        }

        if !hasUsableVideoSource && isStreaming {
            isStreaming = false
        }

        if previousSource != selectedSource {
            previewFeed.show(nil)
            restartSessionIfRunning()
        }

        updateCameraState()
    }

    @MainActor
    private func setSource(_ source: VideoSource) {
        selectedSource = source
        rotation = sourceRotations[source.settingsID] ?? 0
        UserDefaults.standard.set(source.settingsID, forKey: SettingsKey.selectedSource)
    }

    @MainActor
    func startSession() {
        guard permissionGranted else { return }
        if selectedSource == .droidCam {
            startDroidCamSession()
            return
        }
        if selectedSource == .goProWiFi {
            startGoProSession()
            return
        }
        guard let camera = selectedCamera else { return }

        sessionQueue.async { [weak self] in
            guard let self = self else { return }

            self.captureSession.beginConfiguration()
            self.captureSession.sessionPreset = .high

            // Remove existing inputs
            for input in self.captureSession.inputs {
                self.captureSession.removeInput(input)
            }

            // Add camera input
            do {
                let input = try AVCaptureDeviceInput(device: camera)
                if self.captureSession.canAddInput(input) {
                    self.captureSession.addInput(input)
                }
            } catch {
                logger.error("Error setting up camera input: \(error.localizedDescription)")
                return
            }

            // Add video output
            if self.captureSession.canAddOutput(self.videoOutput) {
                self.captureSession.addOutput(self.videoOutput)
                self.videoOutput.videoSettings = [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
                ]
                self.videoOutput.setSampleBufferDelegate(self, queue: DispatchQueue(label: "com.celluloid.videoQueue"))
                self.videoOutput.alwaysDiscardsLateVideoFrames = true
            }

            self.captureSession.commitConfiguration()
            self.captureSession.startRunning()

            Task { @MainActor in
                self.isRunning = true
            }
        }
    }

    @MainActor
    func stopSession() {
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            self.captureSession.stopRunning()
            self.networkClient?.stop()
            self.networkClient = nil

            // Stop the sink stream so the extension stops pulling frames; frames reconnect while streaming
            self.disconnectSink()

            Task { @MainActor [weak self] in
                self?.isRunning = false
                self?.networkSourceConnected = false
                logger.info("Camera session stopped, sink stream connection reset")
            }
        }
    }

    @MainActor
    func switchSource(to source: VideoSource) {
        guard source != selectedSource else { return }
        setSource(source)
        previewFeed.show(nil)
        restartSessionIfRunning()
    }

    /// Reconnect after the DroidCam address was edited
    @MainActor
    func reconnectDroidCam() {
        guard selectedSource == .droidCam else { return }
        restartSessionIfRunning()
    }

    @MainActor
    func rotateClockwise() {
        rotation = (rotation + 90) % 360
        if let source = selectedSource {
            sourceRotations[source.settingsID] = rotation
            UserDefaults.standard.set(sourceRotations, forKey: SettingsKey.sourceRotations)
        }
    }

    @MainActor
    private func restartSessionIfRunning() {
        if isRunning {
            stopSession()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                self?.startSession()
            }
        }
    }

    /// Save the Wi-Fi password the GoPro joins, then (re)connect
    @MainActor
    func setGoProPassword(_ password: String) {
        guard !goProSSID.isEmpty, !password.isEmpty else { return }
        WiFiPasswordStore.save(password, ssid: goProSSID)
        goProNeedsPassword = false
        reconnectGoPro()
    }

    /// A GoPro, over Wi-Fi or as a USB webcam
    @MainActor var isGoProSource: Bool {
        if selectedSource == .goProWiFi { return true }
        guard let name = selectedCamera?.localizedName else { return false }
        return name.localizedCaseInsensitiveContains("GoPro") || name.localizedCaseInsensitiveContains("HERO")
    }

    /// Over Wi-Fi the livestream restarts with the new lens; on USB the webcam does
    @MainActor
    func setGoProLens(_ lens: GoProLens) {
        guard lens != goProLens else { return }
        goProLens = lens
        UserDefaults.standard.set(lens.rawValue, forKey: SettingsKey.goProLens)
        if selectedSource == .goProWiFi {
            if let client = networkClient as? GoProWiFiClient {
                client.setLens(lens)
            } else {
                reconnectGoPro()
            }
        } else if isGoProSource {
            goProStatus = "Switching to \(lens.title)"
            GoProUSB.setLens(lens) { error in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.goProStatus = error ?? ""
                    // The webcam restart drops the capture session's stream; give the camera
                    // a moment to send again, then capture afresh
                    if error == nil {
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        self.restartSessionIfRunning()
                    }
                }
            }
        }
    }

    /// Ask the camera which networks it sees. Bluetooth is busy while streaming, so stop first.
    @MainActor
    func scanGoProNetworks() {
        guard selectedSource == .goProWiFi, !isScanningGoPro else { return }
        isScanningGoPro = true
        if isRunning { stopSession() }
        GoProWiFiClient.scanNetworks(onStatus: { status in
            Task { @MainActor [weak self] in self?.goProStatus = status }
        }, completion: { networks in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isScanningGoPro = false
                self.goProNetworks = networks
                if networks.isEmpty {
                    self.goProStatus = "No network that both the GoPro and this Mac know"
                } else if !networks.contains(self.goProSSID) {
                    self.goProSSID = ""
                    self.goProStatus = "Choose a Wi-Fi network"
                } else {
                    self.goProStatus = ""
                    self.updateCameraState()
                }
            }
        })
    }

    @MainActor
    func chooseGoProNetwork(_ ssid: String) {
        guard ssid != goProSSID else { return }
        goProSSID = ssid
        if WiFiPasswordStore.load(ssid: ssid) == nil {
            if isRunning { stopSession() }
            goProStatus = "Enter the password for \(ssid)"
            goProNeedsPassword = true
        } else {
            reconnectGoPro()
        }
    }

    @MainActor
    func reconnectGoPro() {
        guard selectedSource == .goProWiFi else { return }
        if isRunning {
            restartSessionIfRunning()
        } else {
            // The first start stops early without a saved password, so start now that there is one
            updateCameraState()
        }
    }

    @MainActor
    private func startDroidCamSession() {
        guard let client = DroidCamClient(address: droidCamAddress) else {
            logger.error("Invalid DroidCam address: \(self.droidCamAddress)")
            return
        }
        startNetworkSession(client)
    }

    @MainActor
    private func startGoProSession() {
        guard !isScanningGoPro else { return }
        guard let password = WiFiPasswordStore.load(ssid: goProSSID),
              let client = GoProWiFiClient(ssid: goProSSID, password: password, lens: goProLens) else {
            goProStatus = goProSSID.isEmpty ? "Choose a Wi-Fi network" : "Enter the password for \(goProSSID)"
            goProNeedsPassword = !goProSSID.isEmpty
            return
        }
        goProStatus = ""
        goProNeedsPassword = false
        client.onStatus = { [weak self] status in
            Task { @MainActor [weak self] in
                self?.goProStatus = status
                // A wrong password is the usual reason; let it be typed again
                if status.hasPrefix("Wi-Fi failed") { self?.goProNeedsPassword = true }
            }
        }
        startNetworkSession(client)
    }

    @MainActor
    private func startNetworkSession(_ client: NetworkFrameClient) {
        client.onFrame = { [weak self] image in
            self?.processFrame(image)
        }
        client.onConnectionChange = { [weak self] connected in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.networkSourceConnected = connected
                // While reconnecting the preview shows "Connecting…" and the virtual camera goes black
                if !connected {
                    self.previewFeed.show(nil)
                    self.outputFeed.show(nil)
                    if self.isStreaming {
                        self.sendBlackFrame()
                    }
                }
            }
        }

        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            self.networkClient = client
            client.start()
            Task { @MainActor in
                self.isRunning = true
            }
        }
    }

    @MainActor
    func resetAdjustments() {
        contrast = 1.0
        saturation = 1.0
        exposure = 0.0
        temperature = 6500
        shadows = 0.0
        noiseReduction = 0.0
        faceMask = FaceMaskSettings()  // The Blur Faces switch itself stays as it is
        backgroundStrength = BackgroundBlur.defaultStrength
        cropRegion = .full
    }

    // MARK: - Preview Window Control

    @MainActor
    func previewWindowOpened() {
        previewWindowIsOpen = true
        updateCameraState()
    }

    @MainActor
    func previewWindowClosed() {
        previewWindowIsOpen = false
        updateCameraState()
    }

    @MainActor
    func outputWindowOpened() {
        outputWindowIsOpen = true
        updateCameraState()
    }

    @MainActor
    func outputWindowClosed() {
        outputWindowIsOpen = false
        outputFeed.show(nil)
        updateCameraState()
    }

    @MainActor
    private func updateCameraState() {
        // Keep running if: preview or output window is open OR the user started streaming.
        // An external app opening the virtual camera no longer starts it; output is manual.
        let shouldBeRunning = previewWindowIsOpen || outputWindowIsOpen || isStreaming || spyMode
        logger.info("updateCameraState: shouldBeRunning=\(shouldBeRunning), previewWindowIsOpen=\(self.previewWindowIsOpen), outputWindowIsOpen=\(self.outputWindowIsOpen), isStreaming=\(self.isStreaming), externalAppIsStreaming=\(self.externalAppIsStreaming), isRunning=\(self.isRunning), permissionGranted=\(self.permissionGranted)")

        if shouldBeRunning && !isRunning && permissionGranted {
            logger.info("Starting camera session...")
            startSession()
        } else if !shouldBeRunning && isRunning {
            logger.info("Stopping camera session...")
            stopSession()
        }
    }

    /// Fit the crop region into the output frame, centered, with black outside it
    @MainActor
    private func applyCrop(to image: CIImage) -> CIImage {
        cropRegion.fit(image, into: CGSize(width: CelluloidShared.width, height: CelluloidShared.height))
    }

    /// Apply color filters only (no crop) - call once per frame
    @MainActor
    private func applyColorFilters(to image: CIImage) -> CIImage {
        var outputImage = image

        // Reduce noise first, before any brightening makes it more visible
        if noiseReduction > 0, let noiseFilter = CIFilter(name: "CINoiseReduction") {
            noiseFilter.setValue(outputImage, forKey: kCIInputImageKey)
            noiseFilter.setValue(noiseReduction * 0.1, forKey: "inputNoiseLevel")  // Scale 0-1 to 0-0.1
            noiseFilter.setValue(0.4, forKey: kCIInputSharpnessKey)  // Core Image default, keeps edges
            if let result = noiseFilter.outputImage {
                outputImage = result
            }
        }

        // Apply color controls (contrast, saturation)
        if let colorControls = CIFilter(name: "CIColorControls") {
            colorControls.setValue(outputImage, forKey: kCIInputImageKey)
            colorControls.setValue(contrast, forKey: kCIInputContrastKey)
            colorControls.setValue(saturation, forKey: kCIInputSaturationKey)
            if let result = colorControls.outputImage {
                outputImage = result
            }
        }

        // Apply exposure adjustment
        if exposure != 0 {
            if let exposureFilter = CIFilter(name: "CIExposureAdjust") {
                exposureFilter.setValue(outputImage, forKey: kCIInputImageKey)
                exposureFilter.setValue(exposure, forKey: kCIInputEVKey)
                if let result = exposureFilter.outputImage {
                    outputImage = result
                }
            }
        }

        // Lift shadows; highlightAmount 1.0 leaves highlights unchanged
        if shadows > 0, let shadowFilter = CIFilter(name: "CIHighlightShadowAdjust") {
            shadowFilter.setValue(outputImage, forKey: kCIInputImageKey)
            shadowFilter.setValue(shadows, forKey: "inputShadowAmount")
            shadowFilter.setValue(1.0, forKey: "inputHighlightAmount")
            if let result = shadowFilter.outputImage {
                outputImage = result
            }
        }

        // Apply temperature adjustment
        if temperature != 6500 {
            if let tempFilter = CIFilter(name: "CITemperatureAndTint") {
                tempFilter.setValue(outputImage, forKey: kCIInputImageKey)
                let neutral = CIVector(x: CGFloat(temperature), y: 0)
                tempFilter.setValue(neutral, forKey: "inputNeutral")
                tempFilter.setValue(CIVector(x: 6500, y: 0), forKey: "inputTargetNeutral")
                if let result = tempFilter.outputImage {
                    outputImage = result
                }
            }
        }

        // Some filters grow the extent at the edges; keep the frame size the crop math expects
        return outputImage.cropped(to: image.extent)
    }

    // MARK: - CoreMediaIO Sink Stream Connection

    private var sinkConnectionRetries = 0
    private let maxSinkRetries = 5
    // Whether the sink should be connected; stops pending retries after disconnectSink(). Only touched on sinkConnectionQueue
    private var sinkWanted = false

    private func connectToSinkStream() {
        sinkConnectionQueue.async { [weak self] in
            self?.sinkWanted = true
            self?.performSinkStreamConnection()
        }
    }

    /// Stops the sink stream and clears the connection. Not on sinkConnectionQueue.
    func disconnectSink() {
        sinkConnectionQueue.sync {
            sinkWanted = false
            stopSinkStream()
        }
    }

    /// Call on sinkConnectionQueue
    private func stopSinkStream() {
        if isConnectedToSinkStream {
            let status = CMIODeviceStopStream(sinkDeviceID, sinkStreamID)
            logger.info("CMIODeviceStopStream status: \(status)")
        }
        isConnectedToSinkStream = false
        sinkQueue = nil
        sinkStreamID = 0
        sinkDeviceID = 0
        readyToEnqueue = false
        sinkConnectionRetries = 0
        framesDroppedSinceLastSend = 0
    }

    private func retrySinkConnection() {
        sinkConnectionRetries += 1
        if sinkConnectionRetries <= maxSinkRetries {
            print("Retrying sink connection (attempt \(sinkConnectionRetries)/\(maxSinkRetries))...")
            sinkConnectionQueue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard self?.sinkWanted == true else { return }
                self?.performSinkStreamConnection()
            }
        } else {
            print("Failed to connect to sink stream after \(maxSinkRetries) attempts")
        }
    }

    private func performSinkStreamConnection() {
        // Allow apps to access camera extensions
        var allow: UInt32 = 1
        var propAddress = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyAllowScreenCaptureDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        CMIOObjectSetPropertyData(
            CMIOObjectID(kCMIOObjectSystemObject),
            &propAddress,
            0,
            nil,
            UInt32(MemoryLayout<UInt32>.size),
            &allow
        )

        // Get all devices
        var dataSize: UInt32 = 0
        var devicesAddress = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )

        var status = CMIOObjectGetPropertyDataSize(
            CMIOObjectID(kCMIOObjectSystemObject),
            &devicesAddress,
            0,
            nil,
            &dataSize
        )

        guard status == noErr else {
            logger.error("Failed to get devices data size: \(status)")
            return
        }

        let deviceCount = Int(dataSize) / MemoryLayout<CMIODeviceID>.size
        var deviceIDs = [CMIODeviceID](repeating: 0, count: deviceCount)

        status = CMIOObjectGetPropertyData(
            CMIOObjectID(kCMIOObjectSystemObject),
            &devicesAddress,
            0,
            nil,
            dataSize,
            &dataSize,
            &deviceIDs
        )

        guard status == noErr else {
            logger.error("Failed to get devices: \(status)")
            return
        }

        logger.info("Found \(deviceCount) CMIO devices")

        // Find the virtual camera device
        for deviceID in deviceIDs {
            if let name = getDeviceName(deviceID), name.contains(virtualCameraName) {
                logger.info("Found virtual camera device: \(name)")
                findSinkStream(for: deviceID)
                return
            }
        }

        logger.info("\(self.virtualCameraName) device not found - will retry")
        retrySinkConnection()
    }

    private func getDeviceName(_ deviceID: CMIODeviceID) -> String? {
        var nameAddress = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOObjectPropertyName),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )

        var dataSize = UInt32(MemoryLayout<CFString?>.size)
        var name: Unmanaged<CFString>?

        let status = withUnsafeMutablePointer(to: &name) { namePtr in
            CMIOObjectGetPropertyData(
                deviceID,
                &nameAddress,
                0,
                nil,
                dataSize,
                &dataSize,
                namePtr
            )
        }

        guard status == noErr, let unmanagedName = name else {
            return nil
        }

        return unmanagedName.takeUnretainedValue() as String
    }

    private func findSinkStream(for deviceID: CMIODeviceID) {
        self.sinkDeviceID = deviceID

        var streamsAddress = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyStreams),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )

        var dataSize: UInt32 = 0
        var status = CMIOObjectGetPropertyDataSize(deviceID, &streamsAddress, 0, nil, &dataSize)

        guard status == noErr else {
            logger.error("Failed to get streams data size: \(status)")
            return
        }

        let streamCount = Int(dataSize) / MemoryLayout<CMIOStreamID>.size
        var streamIDs = [CMIOStreamID](repeating: 0, count: streamCount)

        status = CMIOObjectGetPropertyData(deviceID, &streamsAddress, 0, nil, dataSize, &dataSize, &streamIDs)

        guard status == noErr else {
            logger.error("Failed to get streams: \(status)")
            return
        }

        logger.info("Found \(streamCount) streams on the virtual camera")

        // Find the sink stream by name
        for streamID in streamIDs {
            if let name = getStreamName(streamID), name.contains(sinkStreamName) {
                logger.info("Found sink stream: \(name)")
                connectToStream(streamID)
                return
            }
        }

        logger.warning("No sink stream found on the virtual camera")
    }

    private func getStreamName(_ streamID: CMIOStreamID) -> String? {
        var nameAddress = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOObjectPropertyName),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )

        var dataSize = UInt32(MemoryLayout<CFString?>.size)
        var name: Unmanaged<CFString>?

        let status = withUnsafeMutablePointer(to: &name) { namePtr in
            CMIOObjectGetPropertyData(streamID, &nameAddress, 0, nil, dataSize, &dataSize, namePtr)
        }

        guard status == noErr, let unmanagedName = name else {
            return nil
        }

        return unmanagedName.takeUnretainedValue() as String
    }

    private func connectToStream(_ streamID: CMIOStreamID) {
        self.sinkStreamID = streamID

        logger.info("Attempting to connect to sink stream ID: \(streamID)")

        let refCon = Unmanaged.passUnretained(self).toOpaque()
        var queue: Unmanaged<CMSimpleQueue>?

        let status = CMIOStreamCopyBufferQueue(
            streamID,
            { (streamID: CMIOStreamID, token: UnsafeMutableRawPointer?, refcon: UnsafeMutableRawPointer?) in
                guard let refcon = refcon else { return }
                let manager = Unmanaged<CameraManager>.fromOpaque(refcon).takeUnretainedValue()
                manager.readyToEnqueue = true
                print("Sink stream callback - ready to enqueue next frame")
            },
            refCon,
            &queue
        )

        logger.info("CMIOStreamCopyBufferQueue status: \(status)")

        if status == noErr, let simpleQueue = queue?.takeRetainedValue() {
            self.sinkQueue = simpleQueue
            logger.info("Got buffer queue, starting sink stream...")

            let startStatus = CMIODeviceStartStream(sinkDeviceID, streamID)

            logger.info("CMIODeviceStartStream status: \(startStatus)")

            if startStatus == noErr {
                self.isConnectedToSinkStream = true
                self.readyToEnqueue = true
                self.sinkConnectionRetries = 0  // Reset retry counter on success
                logger.info("Successfully connected to sink stream and ready to send frames")
            } else {
                logger.error("Failed to start sink stream: \(startStatus)")
            }
        } else {
            logger.error("Failed to get buffer queue: \(status)")
        }
    }

    private var framesSentCount = 0
    private var lastLoggedFrameCount = 0
    private var framesDroppedSinceLastSend = 0
    
    /// Maximum number of consecutive dropped frames before forcing a reconnection.
    /// Set to 60 frames, which represents approximately 2 seconds at 30fps.
    private let maxDroppedFramesBeforeReconnect = 60

    private func sendFrameToSinkStream(_ sampleBuffer: CMSampleBuffer) {
        guard isConnectedToSinkStream, let queue = sinkQueue else {
            if !isConnectedToSinkStream {
                logger.info("Not connected to sink stream, attempting connection...")
                connectToSinkStream()
            }
            return
        }

        guard readyToEnqueue else {
            framesDroppedSinceLastSend += 1
            // If we've dropped too many frames, force reconnection
            if framesDroppedSinceLastSend > maxDroppedFramesBeforeReconnect {
                logger.warning("Dropped \(self.framesDroppedSinceLastSend) frames, forcing reconnection")
                stopSinkStream()
                connectToSinkStream()
            }
            return
        }

        framesDroppedSinceLastSend = 0
        readyToEnqueue = false

        let enqueueStatus = CMSimpleQueueEnqueue(queue, element: Unmanaged.passRetained(sampleBuffer).toOpaque())
        if enqueueStatus != noErr {
            logger.error("Failed to enqueue buffer: \(enqueueStatus)")
            readyToEnqueue = true
        } else {
            framesSentCount += 1
            if framesSentCount % 30 == 0 {
                logger.info("Sent \(self.framesSentCount) frames to sink stream")
                lastLoggedFrameCount = framesSentCount
            }
        }
    }

}

extension CameraManager: AVCaptureVideoDataOutputSampleBufferDelegate {
    nonisolated func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let inputPixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        processFrame(CIImage(cvPixelBuffer: inputPixelBuffer))
    }

    /// Shared pipeline for every source: rotate, find people and faces, filter, mask, preview, crop, output
    nonisolated func processFrame(_ sourceImage: CIImage) {
        // Rotate and detect here, off the main thread, on exactly the frame that will be masked
        let settings = frameSettings.withLock { $0 }
        let ciImage = sourceImage.rotated(clockwiseDegrees: settings.rotation)
        let faces: [FaceRegion]? = settings.blurFaces
            ? faceMasker.faces(in: ciImage, settings: settings.faceMask)
            : []
        let person = settings.blurBackground ? backgroundBlur.personMask(in: ciImage) : nil

        Task { @MainActor [weak self] in
            guard let self = self else { return }

            let aspect = ciImage.extent.width / ciImage.extent.height
            if abs(aspect - self.sourceAspect) > 0.001 {
                self.sourceAspect = aspect
            }

            // Apply color filters ONCE (shared between preview and output)
            // Blurs go on here so preview, spy recordings and output all get them
            var colored = self.applyColorFilters(to: ciImage)
            if settings.blurBackground {
                colored = BackgroundBlur.apply(to: colored, person: person, strength: settings.backgroundStrength)
            }
            var filteredImage = FaceMasker.blur(colored, faces: faces, settings: settings.faceMask)

            let needsOutput = self.isStreaming || self.outputWindowIsOpen
            if self.previewWindowIsOpen && needsOutput {
                // Both are drawn from this, so run the blurs once. Color filters alone are cheaper to
                // run twice than to store at full size.
                let extent = filteredImage.extent
                if settings.blurBackground || faces?.isEmpty != true,
                   extent.origin == .zero, let shared = self.getPooledPixelBuffer(size: extent.size) {
                    self.context.render(filteredImage, to: shared, bounds: extent, colorSpace: CGColorSpaceCreateDeviceRGB())
                    filteredImage = CIImage(cvPixelBuffer: shared)
                }
            }

            // Preview uses filtered image without crop (shows full frame with crop overlay)
            let previewImage = filteredImage

            if self.spyMode {
                SpyRecorder.shared.process(previewImage)
            }

            // Output applies the crop region on top of the filtered image (already output-sized)
            let outputImage = self.applyCrop(to: filteredImage)

            let outputWidth = CGFloat(CelluloidShared.width)
            let outputHeight = CGFloat(CelluloidShared.height)

            if self.previewWindowIsOpen, let previewBuffer = self.renderPreview(previewImage) {
                self.previewFeed.show(previewBuffer)
            }

            // Render output image (with crop) for the virtual camera and/or the pop-out window
            if needsOutput, let outputBuffer = self.getPooledPixelBuffer() {
                let outputScaleX = outputWidth / outputImage.extent.width
                let outputScaleY = outputHeight / outputImage.extent.height
                let scaledOutput = outputImage.transformed(by: CGAffineTransform(scaleX: outputScaleX, y: outputScaleY))

                self.context.render(
                    scaledOutput,
                    to: outputBuffer,
                    bounds: CGRect(x: 0, y: 0, width: outputWidth, height: outputHeight),
                    colorSpace: CGColorSpaceCreateDeviceRGB()
                )

                if self.outputWindowIsOpen {
                    self.outputFeed.show(outputBuffer)
                }

                // Send to sink stream, only while streaming
                guard self.isStreaming else { return }
                nonisolated(unsafe) let sendBuffer = outputBuffer
                self.sinkConnectionQueue.async { [weak self] in
                    guard let self = self else { return }
                    if let sampleBuffer = self.createSampleBuffer(from: sendBuffer) {
                        self.sendFrameToSinkStream(sampleBuffer)
                    }
                }
            }
        }
    }

    /// Sends one black frame to the virtual camera. The installed extension keeps showing the last
    /// frame it received, so this is what viewers see after streaming stops or the app quits.
    /// Waits up to ~100 ms for the sink to accept it.
    @MainActor
    func sendBlackFrame() {
        let bounds = CGRect(x: 0, y: 0, width: CelluloidShared.width, height: CelluloidShared.height)
        guard let buffer = getPooledPixelBuffer() else { return }
        context.render(CIImage(color: .black).cropped(to: bounds), to: buffer, bounds: bounds, colorSpace: CGColorSpaceCreateDeviceRGB())
        guard let sampleBuffer = createSampleBuffer(from: buffer) else { return }

        nonisolated(unsafe) let blackFrame = sampleBuffer
        sinkConnectionQueue.sync {
            guard self.isConnectedToSinkStream else { return }
            for _ in 0..<10 {
                if self.readyToEnqueue {
                    self.sendFrameToSinkStream(blackFrame)
                    return
                }
                usleep(10_000)
            }
            logger.warning("Sink not ready, black frame not sent")
        }
    }

    /// Render the whole frame for the panel, fitted into the preview size without stretching
    @MainActor
    private func renderPreview(_ image: CIImage) -> CVPixelBuffer? {
        let extent = image.extent
        let scale = min(previewPixelSize.width / extent.width, previewPixelSize.height / extent.height)
        let size = CGSize(width: (extent.width * scale).rounded(), height: (extent.height * scale).rounded())
        guard let buffer = getPooledPixelBuffer(size: size) else { return nil }

        let scaled = image
            .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
            .transformed(by: CGAffineTransform(scaleX: size.width / extent.width, y: size.height / extent.height),
                         highQualityDownsample: true)
        context.render(scaled, to: buffer, bounds: CGRect(origin: .zero, size: size), colorSpace: CGColorSpaceCreateDeviceRGB())
        return buffer
    }

    /// Get a pixel buffer from the pool for its size, output-sized by default
    @MainActor
    private func getPooledPixelBuffer(size: CGSize? = nil) -> CVPixelBuffer? {
        let width = size.map { Int($0.width) } ?? CelluloidShared.width
        let height = size.map { Int($0.height) } ?? CelluloidShared.height
        let key = "\(width)×\(height)"
        if pixelBufferPools[key] == nil {
            pixelBufferPools[key] = makePixelBufferPool(width: width, height: height)
        }
        guard let pool = pixelBufferPools[key] else {
            logger.warning("Pixel buffer pool not available")
            return nil
        }

        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBuffer)

        if status != kCVReturnSuccess {
            logger.warning("Failed to get pixel buffer from pool: \(status)")
            return nil
        }

        // Layers show untagged surfaces in the screen's own colors, which oversaturates on P3
        if let surface = pixelBuffer.flatMap({ CVPixelBufferGetIOSurface($0)?.takeUnretainedValue() }),
           let sRGB = CGColorSpace(name: CGColorSpace.sRGB)?.copyPropertyList() {
            IOSurfaceSetValue(surface, kIOSurfaceColorSpace, sRGB)
        }
        return pixelBuffer
    }

    /// Create sample buffer from CVPixelBuffer directly (no CGImage intermediate)
    private func createSampleBuffer(from pixelBuffer: CVPixelBuffer) -> CMSampleBuffer? {
        var formatDescription: CMFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDescription
        )

        guard let format = formatDescription else { return nil }

        let currentTime = CMClockGetTime(CMClockGetHostTimeClock())
        var timingInfo = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: currentTime,
            decodeTimeStamp: .invalid
        )

        var sampleBuffer: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: format,
            sampleTiming: &timingInfo,
            sampleBufferOut: &sampleBuffer
        )

        return sampleBuffer
    }
}
