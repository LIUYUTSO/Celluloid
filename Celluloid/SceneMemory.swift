//
//  SceneMemory.swift
//  Celluloid
//

/// A green screen learned from the scene: remembers the color of each spot that holds still with
/// nobody on it, and uses that to steady the AI's person mask.
nonisolated struct SceneMemory {
    static let width = 384
    static let height = 216

    // Tuned for the ~15 masks a second BackgroundBlur asks for
    private static let settleFrames: UInt8 = 5  // Still and empty this long before it is remembered
    private static let slowBlend: Float = 0.19  // Share of a slow change taken in per mask

    private struct Spot {
        var memory = SIMD3<Float>.zero
        var previous = SIMD3<Float>.zero
        var alpha: Float = 0
        var empty: UInt8 = 0  // Frames in a row with nothing moving and nobody there
        var remembered = false
        var seen = false
    }

    private var spots = [Spot](repeating: Spot(), count: width * height)

    /// `frame` is RGBA and `person` the AI mask, both `width` × `height`. Returns the steadied mask.
    mutating func steady(frame: [UInt8], person: [UInt8]) -> [UInt8] {
        var mask = [UInt8](repeating: 0, count: spots.count)
        frame.withUnsafeBufferPointer { frame in
            spots.withUnsafeMutableBufferPointer { spots in
                for i in 0..<spots.count {
                    var spot = spots[i]
                    let color = SIMD3<Float>(Float(frame[i * 4]), Float(frame[i * 4 + 1]), Float(frame[i * 4 + 2])) / 255
                    let ai = Float(person[i]) / 255

                    // 0 = holding still, 1 = clearly moving. Everything here ramps: hard cutoffs speckle
                    let moving = spot.seen ? Self.ramp(Self.distance(color, spot.previous), 0.03, 0.1) : 1
                    spot.previous = color

                    spot.empty = ai < 0.1 && moving < 0.5 ? min(spot.empty, 254) + 1 : 0
                    if spot.empty >= Self.settleFrames {
                        spot.memory = spot.remembered ? spot.memory + (color - spot.memory) * Self.slowBlend : color
                        spot.remembered = true
                    }

                    // Looks like the remembered background: overrule the AI's doubts, not its certainty
                    var target = ai
                    if spot.remembered {
                        let differs = Self.ramp(Self.distance(color, spot.memory), 0.05, 0.14)
                        target = ai * max(differs, Self.ramp(ai, 0.6, 0.9))
                    }

                    // Where nothing moves the mask barely changes; where something does it follows at once
                    spot.alpha += (target - spot.alpha) * (Self.slowBlend + (1 - Self.slowBlend) * moving)
                    spot.seen = true
                    spots[i] = spot
                    mask[i] = UInt8(spot.alpha * 255)
                }
            }
        }
        return mask
    }

    private static func ramp(_ value: Float, _ from: Float, _ to: Float) -> Float {
        max(0, min(1, (value - from) / (to - from)))
    }

    private static func distance(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float {
        let d = a - b
        return max(abs(d.x), abs(d.y), abs(d.z))
    }
}
