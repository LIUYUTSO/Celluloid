//
//  BackgroundBlur.swift
//  Celluloid
//

import CoreImage
import Vision
import os.log

private let logger = Logger(subsystem: "com.jakespurlock.Celluloid", category: "BackgroundBlur")

/// Keeps people sharp and blurs everything behind them
nonisolated final class BackgroundBlur: @unchecked Sendable {
    static let strengthRange = 0.0...1.0
    static let defaultStrength = 0.5

    private let lock = NSLock()
    // Reused across frames: Vision smooths the outline over time. Only touched under lock
    private var handler = VNSequenceRequestHandler()
    private var request = BackgroundBlur.makeRequest()
    private var extent = CGRect.null

    private static func makeRequest() -> VNGeneratePersonSegmentationRequest {
        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = .balanced  // .accurate is too slow for 30 fps
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        return request
    }

    /// White where a person is, the size of the image. nil means segmentation failed.
    func personMask(in image: CIImage) -> CIImage? {
        lock.lock()
        defer { lock.unlock() }

        // Rotation or another source: start over without the old outline
        if image.extent != extent {
            handler = VNSequenceRequestHandler()
            request = Self.makeRequest()
            extent = image.extent
        }

        do {
            try handler.perform([request], on: image)
        } catch {
            logger.error("Person segmentation failed: \(error.localizedDescription)")
            return nil
        }
        guard let buffer = request.results?.first?.pixelBuffer else { return nil }

        // The mask is smaller than the frame; stretch it back. Its values are coverage, not color
        let mask = CIImage(cvPixelBuffer: buffer, options: [.colorSpace: NSNull()])
        return mask.transformed(by: CGAffineTransform(scaleX: extent.width / mask.extent.width,
                                                      y: extent.height / mask.extent.height)
            .concatenating(CGAffineTransform(translationX: extent.minX, y: extent.minY)))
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
