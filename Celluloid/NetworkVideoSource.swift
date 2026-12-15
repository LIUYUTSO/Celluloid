//
//  NetworkVideoSource.swift
//  Celluloid
//

import Foundation
import CoreImage
import os.log

private let logger = Logger(subsystem: "com.jakespurlock.Celluloid", category: "NetworkVideoSource")

/// A Wi-Fi video source that delivers decoded frames and reconnects on its own
protocol NetworkFrameClient: AnyObject {
    var onFrame: ((CIImage) -> Void)? { get set }
    var onConnectionChange: ((Bool) -> Void)? { get set }
    func start()
    func stop()
}

/// Pulls MJPEG frames from a DroidCam phone over Wi-Fi, reconnecting whenever the stream drops or stalls.
/// URLSession splits multipart/x-mixed-replace itself: each JPEG arrives as its own response, then its bytes.
final class DroidCamClient: NSObject, URLSessionDataDelegate, NetworkFrameClient {
    static let defaultPort = 4747
    private static let reconnectDelay: TimeInterval = 2
    private static let stallTimeout: TimeInterval = 3

    /// Called on the client's queue with each decoded frame
    var onFrame: ((CIImage) -> Void)?
    /// Called on the client's queue when frames start or stop arriving
    var onConnectionChange: ((Bool) -> Void)?

    let url: URL
    private let queue = DispatchQueue(label: "com.celluloid.droidcam")
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var frameData = Data()
    private var frameLength: Int64 = -1
    private var isStarted = false
    private var isConnected = false
    private var lastFrameTime = Date.distantPast
    private var watchdog: DispatchSourceTimer?

    /// Accepts "10.0.0.109:4747", "10.0.0.109" (default port) or a full http:// URL
    init?(address: String) {
        var text = address.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        if !text.contains("://") {
            text = "http://" + text
        }
        guard var components = URLComponents(string: text), components.host?.isEmpty == false else { return nil }
        if components.port == nil {
            components.port = Self.defaultPort
        }
        if components.path.isEmpty || components.path == "/" {
            components.path = "/video"
        }
        guard let url = components.url else { return nil }
        self.url = url
        super.init()
    }

    func start() {
        queue.async { [self] in
            guard !isStarted else { return }
            isStarted = true
            let operationQueue = OperationQueue()
            operationQueue.underlyingQueue = queue
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = Self.stallTimeout
            session = URLSession(configuration: configuration, delegate: self, delegateQueue: operationQueue)
            connect()
            startWatchdog()
        }
    }

    func stop() {
        queue.async { [self] in
            guard isStarted else { return }
            isStarted = false
            watchdog?.cancel()
            watchdog = nil
            task = nil
            session?.invalidateAndCancel()
            session = nil
            setConnected(false)
        }
    }

    private func connect() {
        guard isStarted, let session else { return }
        logger.info("Connecting to \(self.url.absoluteString)")
        frameData = Data()
        frameLength = -1
        // Give the new connection the full stall timeout before the watchdog steps in
        lastFrameTime = Date()
        task = session.dataTask(with: url)
        task?.resume()
    }

    private func scheduleReconnect() {
        queue.asyncAfter(deadline: .now() + Self.reconnectDelay) { [weak self] in
            guard let self, self.isStarted, self.task == nil else { return }
            self.connect()
        }
    }

    private func startWatchdog() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self, self.isStarted, let task = self.task else { return }
            if Date().timeIntervalSince(self.lastFrameTime) > Self.stallTimeout {
                logger.info("No frames for \(Self.stallTimeout)s, reconnecting")
                task.cancel()
            }
        }
        timer.resume()
        watchdog = timer
    }

    private func setConnected(_ connected: Bool) {
        guard connected != isConnected else { return }
        isConnected = connected
        onConnectionChange?(connected)
    }

    // MARK: - URLSessionDataDelegate

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status != 200 {
            logger.warning("DroidCam responded with HTTP \(status)")
            completionHandler(.cancel)
            return
        }
        // Each image/jpeg response starts a new frame; the first multipart response is just the envelope
        if response.mimeType == "image/jpeg" {
            finishFrame()
            frameLength = response.expectedContentLength
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard dataTask == task else { return }
        frameData.append(data)
        if frameLength > 0 && frameData.count >= frameLength {
            finishFrame()
        }
    }

    /// Decode and deliver the bytes collected for the current frame
    private func finishFrame() {
        guard !frameData.isEmpty else { return }
        let jpeg = frameData
        frameData = Data()
        frameLength = -1
        guard let image = CIImage(data: jpeg) else { return }
        lastFrameTime = Date()
        setConnected(true)
        onFrame?(image)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard task == self.task else { return }
        logger.info("DroidCam stream ended: \(error?.localizedDescription ?? "closed")")
        self.task = nil
        setConnected(false)
        scheduleReconnect()
    }
}

extension CIImage {
    /// Rotate clockwise by a multiple of 90 degrees, keeping the extent at the origin
    func rotated(clockwiseDegrees degrees: Int) -> CIImage {
        let orientation: CGImagePropertyOrientation
        switch (degrees % 360 + 360) % 360 {
        case 90: orientation = .right
        case 180: orientation = .down
        case 270: orientation = .left
        default: return self
        }
        let rotated = oriented(orientation)
        return rotated.transformed(by: CGAffineTransform(translationX: -rotated.extent.minX, y: -rotated.extent.minY))
    }
}
