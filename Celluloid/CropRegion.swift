//
//  CropRegion.swift
//  Celluloid
//

import Foundation

/// Output boundary as a fraction of the camera frame (0...1, origin top-left).
/// Everything outside it is sent to the virtual camera as black.
struct CropRegion: Equatable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    static let full = CropRegion(x: 0, y: 0, width: 1, height: 1)

    /// Smallest allowed width/height so the box can't collapse
    static let minSize = 0.1

    struct Edges: OptionSet {
        let rawValue: Int
        static let left = Edges(rawValue: 1 << 0)
        static let right = Edges(rawValue: 1 << 1)
        static let top = Edges(rawValue: 1 << 2)
        static let bottom = Edges(rawValue: 1 << 3)
    }

    var isFull: Bool { self == .full }
    var maxX: Double { x + width }
    var maxY: Double { y + height }

    /// Move without changing size, staying inside the frame
    func moved(dx: Double, dy: Double) -> CropRegion {
        var region = self
        region.x = min(max(x + dx, 0), 1 - width)
        region.y = min(max(y + dy, 0), 1 - height)
        return region
    }

    /// Drag the given edges, staying inside the frame and above the minimum size
    func resized(_ edges: Edges, dx: Double, dy: Double) -> CropRegion {
        var left = x, right = maxX, top = y, bottom = maxY
        if edges.contains(.left) { left = min(max(x + dx, 0), right - Self.minSize) }
        if edges.contains(.right) { right = max(min(maxX + dx, 1), left + Self.minSize) }
        if edges.contains(.top) { top = min(max(y + dy, 0), bottom - Self.minSize) }
        if edges.contains(.bottom) { bottom = max(min(maxY + dy, 1), top + Self.minSize) }
        return CropRegion(x: left, y: top, width: right - left, height: bottom - top)
    }

    /// Largest region with the given pixel aspect ratio, centered where this one is
    func withAspect(_ aspect: Double, frameAspect: Double) -> CropRegion {
        // Aspect in normalized units, since x and y are fractions of differently sized axes
        let normalized = aspect / frameAspect
        let width = normalized >= 1 ? 1 : normalized
        let height = normalized >= 1 ? 1 / normalized : 1
        let centered = CropRegion(x: x + self.width / 2 - width / 2, y: y + self.height / 2 - height / 2, width: width, height: height)
        return centered.moved(dx: 0, dy: 0)
    }
}
