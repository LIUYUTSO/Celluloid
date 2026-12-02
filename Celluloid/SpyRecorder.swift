//
//  SpyRecorder.swift
//  Celluloid
//

import AVFoundation
import Combine
import CoreImage
import CoreImage.CIFilterBuiltins
import os.log

private let logger = Logger(subsystem: "com.jakespurlock.Celluloid", category: "SpyRecorder")

/// Spy mode: records the preview (full frame, filters, no crop) whenever it changes.
/// Each clip is written twice at the same time: full quality to ~/Movies/A CAM Spy,
/// and a separately encoded low-resolution copy straight into iCloud Drive/A CAM Spy.
@MainActor
final class SpyRecorder: ObservableObject {
    static let shared = SpyRecorder()

    @Published private(set) var isRecording = false

    // Motion detection on a tiny grayscale thumbnail
    private let thumbWidth = 64
    private let thumbHeight = 36
    private let pixelThreshold = 25          // 0–255 brightness change that counts as "changed"
    private let changedFraction = 0.01       // share of thumbnail pixels that must change
    private let referenceInterval = 0.25     // compare against the thumbnail from ~this long ago
    private let stopAfterStill = 5.0         // keep recording this long after the last change

    private let lowResLongSide: CGFloat = 640
    private let lowResBitRate = 800_000

    private let context = CIContext()
    private var reference: [UInt8]?
    private var referenceTime: CFTimeInterval = 0
    private var lastMotionTime: CFTimeInterval = 0
    private var full: ClipWriter?
    private var low: ClipWriter?
    private var clipSize: CGSize = .zero

    private static let localFolder = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Movies/A CAM Spy", isDirectory: true)
    private static let iCloudFolder = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs/A CAM Spy", isDirectory: true)

    /// Feed every preview frame while spy mode is on
    func process(_ image: CIImage) {
        let now = CACurrentMediaTime()
        let time = CMTime(seconds: now, preferredTimescale: 600)

        // Only look for motion every referenceInterval; the frames in between are just recorded (or dropped)
        var moved = false
        if now - referenceTime >= referenceInterval {
            moved = detectMotion(in: image, now: now)
        }
        if moved {
            lastMotionTime = now
        }

        // The source size changed (rotation, other camera): close the clip, the next change starts a new one
        if isRecording && image.extent.size != clipSize {
            stop()
        }

        if !isRecording && moved {
            start(size: image.extent.size, at: time)
        }

        guard isRecording else { return }
        full?.append(image, at: time, context: context)
        low?.append(image, at: time, context: context)

        if now - lastMotionTime > stopAfterStill {
            stop()
        }
    }

    /// Close the current clip (spy mode off or camera gone)
    func stop() {
        full?.finish()
        low?.finish()
        full = nil
        low = nil
        if isRecording {
            isRecording = false
            logger.info("Spy clip finished")
        }
    }

    /// Forget the reference thumbnail so the next frame isn't compared against a stale one
    func reset() {
        stop()
        reference = nil
    }

    // MARK: - Motion

    private func detectMotion(in image: CIImage, now: CFTimeInterval) -> Bool {
        guard let thumb = thumbnail(of: image) else { return false }
        guard let previous = reference else {
            reference = thumb
            referenceTime = now
            return false
        }

        var changed = 0
        for i in 0..<thumb.count where abs(Int(thumb[i]) - Int(previous[i])) > pixelThreshold {
            changed += 1
        }

        reference = thumb
        referenceTime = now
        return Double(changed) / Double(thumb.count) > changedFraction
    }

    private func thumbnail(of image: CIImage) -> [UInt8]? {
        let extent = image.extent
        guard extent.width > 0, extent.height > 0 else { return nil }

        // Lanczos averages the pixels it drops, so sensor noise mostly cancels out
        let scale = CIFilter.lanczosScaleTransform()
        scale.inputImage = image.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
        scale.scale = Float(CGFloat(thumbHeight) / extent.height)
        scale.aspectRatio = Float((CGFloat(thumbWidth) / CGFloat(thumbHeight)) / (extent.width / extent.height))
        guard let small = scale.outputImage else { return nil }

        var pixels = [UInt8](repeating: 0, count: thumbWidth * thumbHeight)
        context.render(
            small,
            toBitmap: &pixels,
            rowBytes: thumbWidth,
            bounds: CGRect(x: 0, y: 0, width: thumbWidth, height: thumbHeight),
            format: .L8,
            colorSpace: nil
        )
        return pixels
    }

    // MARK: - Clips

    private func start(size: CGSize, at time: CMTime) {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let name = "spy-\(formatter.string(from: Date()))"

        let fullWidth = Int(size.width) & ~1
        let fullHeight = Int(size.height) & ~1
        let lowScale = min(1, lowResLongSide / max(size.width, size.height))
        let lowWidth = Int(size.width * lowScale) & ~1
        let lowHeight = Int(size.height * lowScale) & ~1

        do {
            try FileManager.default.createDirectory(at: Self.localFolder, withIntermediateDirectories: true)
            full = try ClipWriter(
                url: Self.localFolder.appendingPathComponent("\(name).mov"),
                width: fullWidth, height: fullHeight,
                codec: .hevc,
                bitRate: fullWidth * fullHeight * 12,   // ~25 Mbps at 1080p
                start: time
            )
        } catch {
            logger.error("Spy local clip failed: \(error.localizedDescription)")
            full = nil
        }

        do {
            try FileManager.default.createDirectory(at: Self.iCloudFolder, withIntermediateDirectories: true)
            low = try ClipWriter(
                url: Self.iCloudFolder.appendingPathComponent("\(name)-low.mov"),
                width: lowWidth, height: lowHeight,
                codec: .h264,
                bitRate: lowResBitRate,
                start: time
            )
        } catch {
            logger.error("Spy iCloud clip failed: \(error.localizedDescription)")
            low = nil
        }

        guard full != nil || low != nil else { return }
        clipSize = size
        isRecording = true
        logger.info("Spy clip started: \(name) \(fullWidth)x\(fullHeight) + \(lowWidth)x\(lowHeight)")
    }
}

/// One movie file. Fragmented, so the part already written stays playable if the app quits mid-clip.
@MainActor
private final class ClipWriter {
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let size: CGSize

    init(url: URL, width: Int, height: Int, codec: AVVideoCodecType, bitRate: Int, start: CMTime) throws {
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        writer.movieFragmentInterval = CMTime(seconds: 2, preferredTimescale: 600)

        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: codec,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: bitRate]
        ])
        input.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ])
        size = CGSize(width: width, height: height)

        writer.add(input)
        guard writer.startWriting() else {
            throw writer.error ?? CocoaError(.fileWriteUnknown)
        }
        writer.startSession(atSourceTime: start)
    }

    func append(_ image: CIImage, at time: CMTime, context: CIContext) {
        guard writer.status == .writing, input.isReadyForMoreMediaData,
              let pool = adaptor.pixelBufferPool else { return }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer)
        guard let buffer else { return }

        let extent = image.extent
        let scaled = image
            .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
            .transformed(by: CGAffineTransform(scaleX: size.width / extent.width, y: size.height / extent.height))
        context.render(scaled, to: buffer, bounds: CGRect(origin: .zero, size: size), colorSpace: CGColorSpaceCreateDeviceRGB())
        adaptor.append(buffer, withPresentationTime: time)
    }

    func finish() {
        guard writer.status == .writing else { return }
        input.markAsFinished()
        nonisolated(unsafe) let writer = writer
        writer.finishWriting {
            if writer.status != .completed {
                logger.error("Spy clip finish failed: \(writer.error?.localizedDescription ?? "unknown")")
            }
        }
    }
}
