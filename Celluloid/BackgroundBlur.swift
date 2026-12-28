//
//  BackgroundBlur.swift
//  Celluloid
//

import CoreImage
import QuartzCore
import Vision
import os.log

private let logger = Logger(subsystem: "com.jakespurlock.Celluloid", category: "BackgroundBlur")

/// Keeps people sharp and blurs everything behind them
nonisolated final class BackgroundBlur: @unchecked Sendable {
    static let strengthRange = 0.0...1.0
    static let defaultStrength = 0.5
    /// Finding people costs far more than the rest of a frame, so at 30 fps every other frame
    /// reuses the last outline
    static let maskInterval: CFTimeInterval = 0.05

    private let lock = NSLock()
    // Reused across frames: Vision smooths the outline over time. Only touched under lock
    private var handler = VNSequenceRequestHandler()
    private var request = BackgroundBlur.makeRequest()
    private var extent = CGRect.null
    private var scene = SceneMemory()
    private var lastMask: CIImage?
    private var lastMaskTime: CFTimeInterval = 0
    private let context = CIContext(options: [.cacheIntermediates: false])

    private static func makeRequest() -> VNGeneratePersonSegmentationRequest {
        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = .balanced  // .accurate is too slow for 30 fps
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        return request
    }

    /// White where a person is, the size of the image. nil means segmentation failed.
    func personMask(in image: CIImage, now: CFTimeInterval = CACurrentMediaTime()) -> CIImage? {
        lock.lock()
        defer { lock.unlock() }

        // Rotation or another source: start over without the old outline
        if image.extent != extent {
            handler = VNSequenceRequestHandler()
            request = Self.makeRequest()
            scene = SceneMemory()
            extent = image.extent
            lastMask = nil
        }
        if let lastMask, now - lastMaskTime < Self.maskInterval { return lastMask }
        lastMask = nil

        do {
            try handler.perform([request], on: image)
        } catch {
            logger.error("Person segmentation failed: \(error.localizedDescription)")
            return nil
        }
        guard let buffer = request.results?.first?.pixelBuffer else { return nil }

        // The mask's values are coverage, not color
        let ai = CIImage(cvPixelBuffer: buffer, options: [.colorSpace: NSNull()])
        let mask = steadied(ai, over: image)
        lastMask = mask
        lastMaskTime = now
        return mask
    }

    /// Check the AI's mask against the remembered scene, at a size the CPU can walk every frame
    private func steadied(_ ai: CIImage, over image: CIImage) -> CIImage {
        let width = SceneMemory.width, height = SceneMemory.height
        let size = CGSize(width: width, height: height)
        let bounds = CGRect(origin: .zero, size: size)

        func pixels(_ input: CIImage, colorSpace: CGColorSpace?) -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: width * height * 4)
            let fitted = input
                .transformed(by: CGAffineTransform(translationX: -input.extent.minX, y: -input.extent.minY))
                .transformed(by: CGAffineTransform(scaleX: size.width / input.extent.width,
                                                   y: size.height / input.extent.height))
            context.render(fitted, toBitmap: &bytes, rowBytes: width * 4, bounds: bounds, format: .RGBA8,
                           colorSpace: colorSpace)
            return bytes
        }

        // Average the frame over small blocks first, so sensor noise doesn't look like movement
        let blocks = image.clampedToExtent()
            .applyingGaussianBlur(sigma: image.extent.width / size.width / 2)
            .cropped(to: image.extent)
        let frame = pixels(blocks, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        let coverage = pixels(ai, colorSpace: nil)
        let person = (0..<width * height).map { coverage[$0 * 4] }

        let mask = scene.steady(frame: frame, person: person)
        let small = CIImage(bitmapData: Data(mask), bytesPerRow: width, size: size, format: .L8, colorSpace: nil)
        // Back to frame size, with a slight blur so the outline ramps smoothly
        return small.clampedToExtent()
            .transformed(by: CGAffineTransform(scaleX: image.extent.width / size.width,
                                               y: image.extent.height / size.height))
            .applyingGaussianBlur(sigma: image.extent.width / size.width)
            .transformed(by: CGAffineTransform(translationX: image.extent.minX, y: image.extent.minY))
            .cropped(to: image.extent)
    }

    /// Blur what `person` doesn't cover, or the whole frame when it is nil
    static func apply(to image: CIImage, person: CIImage?, strength: Double) -> CIImage {
        let extent = image.extent
        let sigma = extent.width * (0.004 + 0.026 * strength)
        func blurred(_ input: CIImage) -> CIImage {
            input.clampedToExtent().applyingGaussianBlur(sigma: sigma).cropped(to: extent)
        }
        guard let person else { return blurred(image) }

        // Cut the person out before blurring, so their colors don't glow around their outline
        let background = image.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: CIImage.empty(),
            kCIInputMaskImageKey: person.applyingFilter("CIColorInvert")
        ]).cropped(to: extent)
        let soft = blurred(background).unpremultiplyingAlpha().settingAlphaOne(in: extent)

        return image.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: soft,
            kCIInputMaskImageKey: person
        ]).cropped(to: extent)
    }
}
