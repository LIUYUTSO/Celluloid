//
//  GoProWiFiSource.swift
//  Celluloid
//

import Foundation
import CoreImage
import CoreVideo
import Darwin
import Security
import os.log

private let logger = Logger(subsystem: "com.jakespurlock.Celluloid", category: "GoProWiFiSource")

/// Live picture from a GoPro HERO11 over Wi-Fi, without a cable.
///
/// Over Bluetooth the camera is told to join the home Wi-Fi and livestream 720p RTMP to this Mac
/// (gopro_livestream.py, Open GoPro SDK). A private mediamtx server takes the stream: only this
/// session's random credentials from the Mac's own subnet may publish, and only this Mac may read.
/// ffmpeg decodes it to BGRA frames for the normal crop / filter pipeline.
final class GoProWiFiClient: NetworkFrameClient {
    static let frameWidth = 1280
    static let frameHeight = 720
    private static let rtmpPort = 1935
    private static let streamPath = "gopro"
    private static let retryDelay: TimeInterval = 2
    private static let cameraRetryDelay: TimeInterval = 5

    var onFrame: ((CIImage) -> Void)?
    var onConnectionChange: ((Bool) -> Void)?
    /// Progress from the Bluetooth side ("Joining A-2.4G", "Streaming", errors)
    var onStatus: ((String) -> Void)?

    private let ssid: String
    private let password: String
    private var lens: GoProLens
    private let queue = DispatchQueue(label: "com.celluloid.gopro")
    private let workDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("acam-gopro", isDirectory: true)
    private var server: Process?
    private var camera: Process?
    private var cameraInput: Pipe?
    private var decoder: Process?
    private var isStarted = false
    private var isConnected = false

    init?(ssid: String, password: String, lens: GoProLens) {
        let ssid = ssid.trimmingCharacters(in: .whitespaces)
        guard !ssid.isEmpty, !password.isEmpty else { return nil }
        self.ssid = ssid
        self.password = password
        self.lens = lens
    }

    func start() {
        queue.async { [self] in
            guard !isStarted else { return }
            guard let tools = Tools.locate() else {
                report("Missing tools: brew install mediamtx ffmpeg; uv tool install open-gopro")
                return
            }
            guard let lan = LANAddress.current() else {
                report("Mac is not on a Wi-Fi / LAN network")
                return
            }
            isStarted = true
            let user = Self.randomToken()
            let pass = Self.randomToken()
            do {
                try startServer(tools: tools, lan: lan, user: user, pass: pass)
            } catch {
                report("RTMP server failed: \(error.localizedDescription)")
                isStarted = false
                return
            }
            let url = "rtmp://\(lan.address):\(Self.rtmpPort)/\(Self.streamPath)?user=\(user)&pass=\(pass)"
            startCamera(tools: tools, url: url)
            startDecoder(tools: tools)
        }
    }

    /// Change the lens on the running stream without dropping Bluetooth or Wi-Fi
    func setLens(_ lens: GoProLens) {
        queue.async { [self] in
            self.lens = lens  // a helper restart keeps the new lens
            guard let input = cameraInput else { return }
            try? input.fileHandleForWriting.write(contentsOf: Data("lens \(lens.rawValue)\n".utf8))
        }
    }

    func stop() {
        queue.async { [self] in
            guard isStarted else { return }
            isStarted = false
            // SIGTERM lets the script stop the camera's stream and release its Wi-Fi before exiting
            if let camera, camera.isRunning {
                camera.terminate()
                DispatchQueue.global().asyncAfter(deadline: .now() + 10) {
                    if camera.isRunning { kill(camera.processIdentifier, SIGKILL) }
                }
            }
            camera = nil
            try? cameraInput?.fileHandleForWriting.close()
            cameraInput = nil
            decoder?.terminate()
            decoder = nil
            server?.terminate()
            server = nil
            try? FileManager.default.removeItem(at: workDirectory.appendingPathComponent("mediamtx.pid"))
            setConnected(false)
        }
    }

    // MARK: - RTMP server

    private func startServer(tools: Tools, lan: LANAddress, user: String, pass: String) throws {
        try FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: true)
        killLeftoverServer()

        let config = """
        logLevel: warn
        api: false
        metrics: false
        pprof: false
        playback: false
        rtsp: false
        hls: false
        webrtc: false
        srt: false
        moq: false
        rtmp: true
        rtmpAddress: :\(Self.rtmpPort)
        authMethod: internal
        authInternalUsers:
        - user: \(user)
          pass: \(pass)
          ips: ['\(lan.subnet)']
          permissions:
          - action: publish
            path: \(Self.streamPath)
        - user: any
          pass:
          ips: ['127.0.0.1/32', '::1/128']
          permissions:
          - action: read
            path: \(Self.streamPath)
        paths:
          \(Self.streamPath):
        """
        let configURL = workDirectory.appendingPathComponent("mediamtx.yml")
        try config.write(to: configURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)

        let process = Process()
        process.executableURL = tools.mediamtx
        process.arguments = [configURL.path]
        process.currentDirectoryURL = workDirectory
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        server = process
        try String(process.processIdentifier).write(to: workDirectory.appendingPathComponent("mediamtx.pid"), atomically: true, encoding: .utf8)
        logger.info("RTMP server listening on \(lan.address):\(Self.rtmpPort), publish allowed from \(lan.subnet)")
    }

    /// A previous run that crashed can leave its server holding the port
    private func killLeftoverServer() {
        let pidURL = workDirectory.appendingPathComponent("mediamtx.pid")
        guard let text = try? String(contentsOf: pidURL, encoding: .utf8), let pid = pid_t(text) else { return }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        if proc_pidpath(pid, &path, UInt32(path.count)) > 0, String(cString: path).hasSuffix("/mediamtx") {
            kill(pid, SIGTERM)
        }
        try? FileManager.default.removeItem(at: pidURL)
    }

    // MARK: - Camera (Bluetooth)

    private func startCamera(tools: Tools, url: String) {
        guard isStarted else { return }
        guard let script = Bundle.main.url(forResource: "gopro_livestream", withExtension: "py") else {
            report("gopro_livestream.py is missing from the app")
            return
        }
        let process = Process()
        process.executableURL = tools.python
        process.arguments = [script.path, ssid, url, String(lens.rawValue)]
        process.environment = Self.sdkEnvironment
        process.currentDirectoryURL = workDirectory
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = output

        var buffer = Data()
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            buffer.append(data)
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = String(decoding: buffer[..<newline], as: UTF8.self)
                buffer.removeSubrange(...newline)
                if line.hasPrefix("status: ") {
                    self?.report(String(line.dropFirst("status: ".count)))
                } else if !line.isEmpty {
                    logger.debug("gopro_livestream: \(line, privacy: .public)")
                }
            }
        }
        process.terminationHandler = { [weak self] finished in
            guard let self else { return }
            self.queue.async {
                guard self.isStarted, self.camera === finished else { return }
                logger.info("Camera script exited (\(finished.terminationStatus)), retrying")
                self.camera = nil
                self.queue.asyncAfter(deadline: .now() + Self.cameraRetryDelay) {
                    if self.isStarted && self.camera == nil {
                        self.startCamera(tools: tools, url: url)
                    }
                }
            }
        }

        do {
            try process.run()
        } catch {
            report("Could not start the camera script: \(error.localizedDescription)")
            return
        }
        // Keep stdin open: the script stops the stream when it closes
        input.fileHandleForWriting.write(Data((password + "\n").utf8))
        camera = process
        cameraInput = input
    }

    // MARK: - Decoder

    private func startDecoder(tools: Tools) {
        guard isStarted else { return }
        let process = Process()
        process.executableURL = tools.ffmpeg
        process.arguments = [
            "-hide_banner", "-loglevel", "error", "-nostdin",
            "-fflags", "nobuffer", "-flags", "low_delay",
            "-hwaccel", "videotoolbox",
            "-i", "rtmp://127.0.0.1:\(Self.rtmpPort)/\(Self.streamPath)",
            "-an", "-vf", "scale=\(Self.frameWidth):\(Self.frameHeight)",
            "-pix_fmt", "bgra", "-f", "rawvideo", "-",
        ]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            report("Could not start ffmpeg: \(error.localizedDescription)")
            return
        }
        decoder = process

        let reader = output.fileHandleForReading
        Thread.detachNewThread { [weak self] in
            self?.readFrames(from: reader.fileDescriptor)
            try? reader.close()
            guard let self else { return }
            // Stream ended or no camera yet: try again while started
            self.queue.async {
                guard self.decoder === process else { return }
                self.decoder = nil
                self.setConnected(false)
                self.queue.asyncAfter(deadline: .now() + Self.retryDelay) {
                    if self.isStarted && self.decoder == nil {
                        self.startDecoder(tools: tools)
                    }
                }
            }
        }
    }

    /// Blocking read of fixed-size BGRA frames until ffmpeg exits
    private func readFrames(from fd: Int32) {
        let width = Self.frameWidth
        let height = Self.frameHeight
        let rowBytes = width * 4
        let frameSize = rowBytes * height
        var frame = [UInt8](repeating: 0, count: frameSize)
        while true {
            var filled = 0
            while filled < frameSize {
                let count = frame.withUnsafeMutableBytes { read(fd, $0.baseAddress! + filled, frameSize - filled) }
                if count <= 0 { return }
                filled += count
            }

            var pixelBuffer: CVPixelBuffer?
            let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
            guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attributes, &pixelBuffer) == kCVReturnSuccess,
                  let pixelBuffer else { continue }
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
                let destinationRowBytes = CVPixelBufferGetBytesPerRow(pixelBuffer)
                frame.withUnsafeBytes { source in
                    for row in 0..<height {
                        memcpy(base + row * destinationRowBytes, source.baseAddress! + row * rowBytes, rowBytes)
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

            queue.async { [weak self] in self?.setConnected(true) }
            onFrame?(CIImage(cvPixelBuffer: pixelBuffer))
        }
    }

    // MARK: - Network list

    /// Networks the camera can see that this Mac has also joined before, in the Mac's preference order.
    /// Without Location permission macOS hides which network the Mac is on right now, so this is the
    /// closest list; the subnet lock on the RTMP server still rejects a camera on any other LAN.
    static func scanNetworks(onStatus: @escaping (String) -> Void, completion: @escaping ([String]) -> Void) {
        DispatchQueue.global().async {
            guard let tools = Tools.locate(),
                  let script = Bundle.main.url(forResource: "gopro_livestream", withExtension: "py") else {
                onStatus("Missing tools: brew install mediamtx ffmpeg; uv tool install open-gopro")
                completion([])
                return
            }
            var seen = Set<String>()
            for line in run(tools.python, [script.path, "--scan"], environment: sdkEnvironment) {
                if line.hasPrefix("network: ") {
                    seen.insert(String(line.dropFirst("network: ".count)))
                } else if line.hasPrefix("status: ") {
                    onStatus(String(line.dropFirst("status: ".count)))
                }
            }
            let known = run(URL(fileURLWithPath: "/usr/sbin/networksetup"), ["-listpreferredwirelessnetworks", "en0"])
                .dropFirst()
                .map { $0.trimmingCharacters(in: .whitespaces) }
            completion(known.filter { seen.contains($0) })
        }
    }

    /// Run a tool to completion and return its output lines
    private static func run(_ executable: URL, _ arguments: [String], environment: [String: String]? = nil) -> [String] {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return [] }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
    }

    // MARK: - Helpers

    private func setConnected(_ connected: Bool) {
        guard connected != isConnected else { return }
        isConnected = connected
        onConnectionChange?(connected)
    }

    private func report(_ status: String) {
        logger.info("GoPro: \(status, privacy: .public)")
        onStatus?(status)
    }

    /// The SDK refuses to start without LANG (apps opened from Finder have none),
    /// and keeps its cohn_db.json in the working directory
    private static var sdkEnvironment: [String: String] {
        var environment = ProcessInfo.processInfo.environment
        environment["LANG"] = "en_US.UTF-8"
        return environment
    }

    private static func randomToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 12)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// Homebrew / uv installs this source runs on
    private struct Tools {
        let mediamtx: URL
        let ffmpeg: URL
        let python: URL

        static func locate() -> Tools? {
            func find(_ candidates: [String]) -> URL? {
                candidates.map { URL(fileURLWithPath: $0) }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
            }
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            guard let mediamtx = find(["/opt/homebrew/bin/mediamtx", "/usr/local/bin/mediamtx"]),
                  let ffmpeg = find(["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"]),
                  let python = find(["\(home)/.local/share/uv/tools/open-gopro/bin/python"]) else { return nil }
            return Tools(mediamtx: mediamtx, ffmpeg: ffmpeg, python: python)
        }
    }
}

/// The Mac's IPv4 address on the Wi-Fi / Ethernet LAN, and its subnet in CIDR form
struct LANAddress {
    let address: String
    let subnet: String

    static func current() -> LANAddress? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        var candidates: [String: LANAddress] = [:]
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let entry = pointer.pointee
            guard let addr = entry.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET), let mask = entry.ifa_netmask else { continue }
            let name = String(cString: entry.ifa_name)
            let ip = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            let netmask = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            guard let lan = LANAddress(ip: ip, netmask: netmask) else { continue }
            candidates[name] = lan
        }
        // Wi-Fi first; skip the GoPro's own USB network (172.2x) and VPN tunnels
        return candidates["en0"] ?? candidates.sorted { $0.key < $1.key }.first { $0.key.hasPrefix("en") && !$0.value.address.hasPrefix("172.2") }?.value
    }

    /// Only private (RFC 1918) addresses count as a LAN
    init?(ip: UInt32, netmask: UInt32) {
        let isPrivate = ip >> 24 == 10 || ip >> 20 == 0xAC1 || ip >> 16 == 0xC0A8
        guard isPrivate, netmask != 0 else { return nil }
        func dotted(_ value: UInt32) -> String {
            [24, 16, 8, 0].map { String((value >> UInt32($0)) & 0xFF) }.joined(separator: ".")
        }
        address = dotted(ip)
        subnet = "\(dotted(ip & netmask))/\(netmask.nonzeroBitCount)"
    }
}

/// The home Wi-Fi password the camera joins, kept in the login Keychain per SSID
enum WiFiPasswordStore {
    private static let service = "A CAM GoPro Wi-Fi"

    static func save(_ password: String, ssid: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: ssid,
        ]
        SecItemDelete(query as CFDictionary)
        var item = query
        item[kSecValueData as String] = Data(password.utf8)
        let status = SecItemAdd(item as CFDictionary, nil)
        if status != errSecSuccess {
            logger.error("Keychain save failed: \(status)")
        }
    }

    static func load(ssid: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: ssid,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
