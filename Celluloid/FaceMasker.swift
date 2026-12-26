//
//  FaceMasker.swift
//  Celluloid
//

import CoreImage
import CoreImage.CIFilterBuiltins
import QuartzCore
import Vision
import os.log

private let logger = Logger(subsystem: "com.jakespurlock.Celluloid", category: "FaceMasker")

/// Finds faces and blurs them. Detection runs on the frame that gets masked, so a moving face
/// is never a frame ahead of its blur.
nonisolated final class FaceMasker: @unchecked Sendable {
    /// How long a face stays blurred after the detector loses it (turned head, hand in the way)
    private static let holdDuration: CFTimeInterval = 0.75

    private let lock = NSLock()
    private var tracked: [(rect: CGRect, lastSeen: CFTimeInterval)] = []  // Only touched under lock
    private var trackedExtent = CGRect.null

    /// Regions to blur, in the image's coordinates. nil means detection failed, so blur everything.
    func faces(in image: CIImage) -> [CGRect]? {
        lock.lock()
        defer { lock.unlock() }

        let request = VNDetectFaceRectanglesRequest()
        do {
            try VNImageRequestHandler(ciImage: image).perform([request])
        } catch {
            logger.error("Face detection failed: \(error.localizedDescription)")
            return nil
        }

        let extent = image.extent
        // Rotation or another source: the remembered positions no longer mean anything
        if extent != trackedExtent {
            tracked = []
            trackedExtent = extent
        }

        let now = CACurrentMediaTime()
        let found = (request.results ?? []).map { Self.padded($0.boundingBox, in: extent) }
        // Keep faces seen moments ago that nothing in this frame accounts for
        let held = tracked.filter { old in
            now - old.lastSeen < Self.holdDuration && !found.contains { Self.isSameFace($0, old.rect) }
        }
        tracked = found.map { ($0, now) } + held
        return tracked.map(\.rect)
    }

    /// The detector boxes eyebrows to chin; grow it to take in the forehead, hair and ears
    private static func padded(_ box: CGRect, in extent: CGRect) -> CGRect {
        // Vision's box is normalized with a bottom-left origin, like CIImage
        let width = box.width * extent.width
        let height = box.height * extent.height
        let centerX = extent.minX + box.midX * extent.width
        let centerY = extent.minY + box.midY * extent.height + height * 0.1
        return CGRect(x: centerX - width * 0.65, y: centerY - height * 0.775, width: width * 1.3, height: height * 1.55)
    }

    private static func isSameFace(_ a: CGRect, _ b: CGRect) -> Bool {
        hypot(a.midX - b.midX, a.midY - b.midY) < min(a.width, b.width) * 0.35
    }

    /// Blur an oval over each face, or the whole frame when `faces` is nil
    static func blur(_ image: CIImage, faces: [CGRect]?) -> CIImage {
        if let faces, faces.isEmpty { return image }

        // Scale the blur with the face so a close-up is as unreadable as a distant one
        let faceWidth = faces?.map(\.width).max() ?? image.extent.width
        let blurred = image.clampedToExtent()
            .applyingGaussianBlur(sigma: faceWidth / 12)
            .cropped(to: image.extent)

        guard let faces else { return blurred }

        var mask = CIImage(color: .black)
        for face in faces {
            let oval = CIFilter.radialGradient()
            oval.center = .zero
            oval.radius0 = 90   // Solid inside this, fading out to radius1
            oval.radius1 = 100
            oval.color0 = .white
            oval.color1 = .black
            guard let circle = oval.outputImage else { return blurred }

            let placed = circle.transformed(by: CGAffineTransform(scaleX: face.width / 200, y: face.height / 200)
                .concatenating(CGAffineTransform(translationX: face.midX, y: face.midY)))
            mask = placed.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: mask])
        }

        let blend = CIFilter.blendWithMask()
        blend.inputImage = blurred
        blend.backgroundImage = image
        blend.maskImage = mask.cropped(to: image.extent)
        return blend.outputImage?.cropped(to: image.extent) ?? blurred
    }
}
