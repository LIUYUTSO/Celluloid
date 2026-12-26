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

/// The look of the face mask, adjustable from the panel
nonisolated struct FaceMaskSettings: Equatable, Sendable {
    var strength = 0.5     // 0...1, how heavy the blur is
    var size = 1.0         // Oval size relative to the default
    var feather = 0.5      // 0...1, how far the blur ramps down past the oval

    static let strengthRange = 0.0...1.0
    static let sizeRange = 0.9...1.6
    static let featherRange = 0.0...1.0
}

/// One oval to blur, in image coordinates
nonisolated struct FaceRegion: Equatable, Sendable {
    var rect: CGRect
    var opacity: Double
}

/// Finds faces and blurs them. Detection runs on the frame that gets masked, so a moving face
/// is never a frame ahead of its blur.
nonisolated final class FaceMasker: @unchecked Sendable {
    /// How long a face stays fully blurred after the detector loses it (turned head, hand in the way)
    private static let holdDuration: CFTimeInterval = 0.75
    private static let fadeDuration: CFTimeInterval = 0.25

    private struct Track {
        var rect: CGRect
        var lastSeen: CFTimeInterval
    }

    private let lock = NSLock()
    private var tracks: [Track] = []  // Only touched under lock
    private var trackedExtent = CGRect.null

    /// Regions to blur. nil means detection failed, so blur everything.
    func faces(in image: CIImage, settings: FaceMaskSettings, now: CFTimeInterval = CACurrentMediaTime()) -> [FaceRegion]? {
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
            tracks = []
            trackedExtent = extent
        }

        let found = (request.results ?? []).map { Self.padded($0.boundingBox, in: extent) }
        update(with: found, now: now)

        return tracks.map { track in
            let fading = now - track.lastSeen - Self.holdDuration
            let opacity = fading <= 0 ? 1 : max(0, 1 - fading / Self.fadeDuration)
            let grow = (settings.size - 1) / 2
            return FaceRegion(rect: track.rect.insetBy(dx: -track.rect.width * grow, dy: -track.rect.height * grow),
                              opacity: opacity)
        }
    }

    /// The mask sits exactly where this frame's faces are; only faces the detector lost linger
    private func update(with found: [CGRect], now: CFTimeInterval) {
        // Pair each detection with at most one remembered face, nearest first
        var pairs: [(track: Int, detection: Int, distance: CGFloat)] = []
        for (t, track) in tracks.enumerated() {
            for (d, rect) in found.enumerated() {
                let distance = hypot(track.rect.midX - rect.midX, track.rect.midY - rect.midY)
                if distance < min(track.rect.width, rect.width) * 0.6 {
                    pairs.append((t, d, distance))
                }
            }
        }
        pairs.sort { $0.distance < $1.distance }

        var matchedTracks = Set<Int>()
        var matchedDetections = Set<Int>()
        for pair in pairs where !matchedTracks.contains(pair.track) && !matchedDetections.contains(pair.detection) {
            matchedTracks.insert(pair.track)
            matchedDetections.insert(pair.detection)
            tracks[pair.track].rect = found[pair.detection]
            tracks[pair.track].lastSeen = now
        }

        tracks += found.indices.filter { !matchedDetections.contains($0) }.map { Track(rect: found[$0], lastSeen: now) }
        tracks.removeAll { now - $0.lastSeen > Self.holdDuration + Self.fadeDuration }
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

    /// Blur an oval over each face, or the whole frame when `faces` is nil
    static func blur(_ image: CIImage, faces: [FaceRegion]?, settings: FaceMaskSettings) -> CIImage {
        if let faces, faces.isEmpty { return image }

        // Scale the blur with the face so a close-up is as unreadable as a distant one
        let faceWidth = faces?.map(\.rect.width).max() ?? image.extent.width
        let radius = faceWidth * (0.055 + 0.075 * settings.strength)

        guard let faces else {
            return image.clampedToExtent().applyingGaussianBlur(sigma: radius).cropped(to: image.extent)
        }

        var mask = CIImage(color: .black)
        for face in faces {
            let oval = CIFilter.radialGradient()
            oval.center = .zero
            // 100 is the oval's edge. The solid part stays put; feather only lengthens the ramp outward.
            oval.radius0 = 90
            oval.radius1 = Float(92 + 68 * settings.feather)
            oval.color0 = CIColor(red: face.opacity, green: face.opacity, blue: face.opacity)
            oval.color1 = .black
            guard let circle = oval.outputImage else { return Self.blur(image, faces: nil, settings: settings) }

            let placed = circle.transformed(by: CGAffineTransform(scaleX: face.rect.width / 200, y: face.rect.height / 200)
                .concatenating(CGAffineTransform(translationX: face.rect.midX, y: face.rect.midY)))
            mask = placed.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: mask])
        }

        // Ease both ends of the ramp (3x² - 2x³) so it has no visible rim
        let curve = CIVector(x: 0, y: 0, z: 3, w: -2)
        mask = mask.applyingFilter("CIColorPolynomial", parameters: [
            "inputRedCoefficients": curve, "inputGreenCoefficients": curve, "inputBlueCoefficients": curve
        ])

        // Only work on the part of the frame the ovals reach; the rest passes through untouched
        let reach = faces.map { $0.rect.insetBy(dx: -$0.rect.width * 0.3, dy: -$0.rect.height * 0.3) }
            .reduce(CGRect.null) { $0.union($1) }
            .intersection(image.extent).integral
        return ramp(image, in: reach, along: mask.cropped(to: reach), radius: radius).composited(over: image)
            .cropped(to: image.extent)
    }

    /// Blur that grows with the mask, so sharp melts into blurred. Each step blends two nearby
    /// radii; blending sharp straight into the full blur would show a double image.
    private static func ramp(_ image: CIImage, in region: CGRect, along mask: CIImage, radius: Double) -> CIImage {
        let steps = [0.06, 0.15, 0.4, 1.0]  // Share of the full radius
        let count = CGFloat(steps.count)
        var output = image.cropped(to: region)
        for (index, share) in steps.enumerated() {
            // This step fades in over its own slice of the mask's 0...1
            let slice = mask.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: count, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: count, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: count, w: 0),
                "inputBiasVector": CIVector(x: -CGFloat(index), y: -CGFloat(index), z: -CGFloat(index), w: 0)
            ]).applyingFilter("CIColorClamp")
            output = image.clampedToExtent()
                .applyingGaussianBlur(sigma: radius * share)
                .cropped(to: region)
                .applyingFilter("CIBlendWithMask", parameters: [
                    kCIInputBackgroundImageKey: output,
                    kCIInputMaskImageKey: slice
                ])
        }
        return output.cropped(to: region)
    }
}
