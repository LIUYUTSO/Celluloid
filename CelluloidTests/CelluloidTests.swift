//
//  CelluloidTests.swift
//  CelluloidTests
//
//  Created by Jake Spurlock on 12/11/25.
//

import Testing
import Foundation
import CoreImage
@testable import Celluloid

struct CelluloidTests {

    // MARK: - Reset Adjustments Test

    @Test @MainActor func resetAdjustmentsResetsToDefaults() async {
        let manager = CameraManager()

        // Give time for async init
        try? await Task.sleep(nanoseconds: 100_000_000)

        // Change values
        manager.contrast = 2.0
        manager.saturation = 1.5
        manager.exposure = 1.0
        manager.temperature = 8000
        manager.shadows = 0.6
        manager.noiseReduction = 0.5

        // Reset
        manager.resetAdjustments()

        // Verify defaults
        #expect(manager.contrast == 1.0)
        #expect(manager.saturation == 1.0)
        #expect(manager.exposure == 0.0)
        #expect(manager.temperature == 6500)
        #expect(manager.shadows == 0.0)
        #expect(manager.noiseReduction == 0.0)
        #expect(manager.cropRegion == .full)
    }

    // MARK: - Shared Constants Tests

    @Test func sharedConstantsHaveCorrectValues() {
        #expect(CelluloidShared.width == 1280)
        #expect(CelluloidShared.height == 720)
    }

    // MARK: - Settings Boundary Tests

    @Test @MainActor func settingsContrastRange() async {
        let manager = CameraManager()
        try? await Task.sleep(nanoseconds: 100_000_000)

        // Test boundary values
        manager.contrast = CameraManager.contrastRange.lowerBound
        #expect(manager.contrast == 0.9)

        manager.contrast = CameraManager.contrastRange.upperBound
        #expect(manager.contrast == 1.1)
    }

    @Test @MainActor func settingsTemperatureRange() async {
        let manager = CameraManager()
        try? await Task.sleep(nanoseconds: 100_000_000)

        // Test boundary values
        manager.temperature = CameraManager.temperatureRange.lowerBound
        #expect(manager.temperature == 4500)

        manager.temperature = CameraManager.temperatureRange.upperBound
        #expect(manager.temperature == 8000)
    }

    // MARK: - Crop Region Tests

    private func isClose(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 1e-9 }

    // Not checked through CameraManager, which loads whatever region the user last saved
    @Test func cropRegionFullCoversWholeFrame() {
        #expect(CropRegion.full == CropRegion(x: 0, y: 0, width: 1, height: 1))
        #expect(CropRegion.full.isFull)
        #expect(!CropRegion(x: 0.1, y: 0, width: 0.9, height: 1).isFull)
    }

    @Test func cropRegionMoveStaysInsideFrame() {
        let region = CropRegion(x: 0.2, y: 0.2, width: 0.5, height: 0.5)

        let moved = region.moved(dx: 0.1, dy: -0.1)
        #expect(isClose(moved.x, 0.3))
        #expect(isClose(moved.y, 0.1))
        #expect(moved.width == 0.5)

        let pushedOut = region.moved(dx: 1.0, dy: -1.0)
        #expect(isClose(pushedOut.x, 0.5))
        #expect(pushedOut.y == 0)
    }

    @Test func cropRegionResizeMovesOnlyDraggedEdges() {
        let region = CropRegion(x: 0.2, y: 0.2, width: 0.5, height: 0.5)

        let resized = region.resized([.left, .bottom], dx: -0.1, dy: 0.1)
        #expect(isClose(resized.x, 0.1))
        #expect(isClose(resized.maxX, 0.7))
        #expect(isClose(resized.y, 0.2))
        #expect(isClose(resized.maxY, 0.8))
    }

    @Test func cropRegionResizeClampsToFrameAndMinimumSize() {
        let region = CropRegion(x: 0.2, y: 0.2, width: 0.5, height: 0.5)

        let past = region.resized([.right, .top], dx: 1.0, dy: -1.0)
        #expect(past.maxX == 1)
        #expect(past.y == 0)

        let collapsed = region.resized(.right, dx: -1.0, dy: 0)
        #expect(isClose(collapsed.width, CropRegion.minSize))
        #expect(isClose(collapsed.x, 0.2))
    }

    @Test func cropRegionPresetsMatchPixelAspect() {
        let frameAspect = 16.0 / 9.0

        let wide = CropRegion.full.withAspect(16.0 / 9.0, frameAspect: frameAspect)
        #expect(wide == .full)

        let square = CropRegion.full.withAspect(1.0, frameAspect: frameAspect)
        #expect(square.height == 1)
        #expect(isClose(square.width * frameAspect / square.height, 1.0))
        #expect(isClose(square.x + square.width / 2, 0.5))

        let tall = CropRegion.full.withAspect(9.0 / 16.0, frameAspect: frameAspect)
        #expect(tall.height == 1)
        #expect(isClose(tall.width * frameAspect / tall.height, 9.0 / 16.0))
    }

    @Test func cropRegionPresetKeepsCenterButStaysInside() {
        let nearEdge = CropRegion(x: 0.8, y: 0.0, width: 0.2, height: 0.2)
        let square = nearEdge.withAspect(1.0, frameAspect: 16.0 / 9.0)
        #expect(isClose(square.maxX, 1))
        #expect(square.y == 0)
    }

    /// Reads one BGRA pixel (x from left, y from top) of an image rendered at the given size
    private func pixel(_ image: CIImage, size: CGSize, x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8) {
        var data = [UInt8](repeating: 0, count: Int(size.width) * Int(size.height) * 4)
        CIContext().render(image, toBitmap: &data, rowBytes: Int(size.width) * 4,
                           bounds: CGRect(origin: .zero, size: size), format: .BGRA8, colorSpace: nil)
        let i = (y * Int(size.width) + x) * 4
        return (data[i + 2], data[i + 1], data[i])
    }

    @Test func cropFitOutputsOnlyRegionNotMaskedFrame() {
        let size = CGSize(width: 1280, height: 720)
        // Left half red, right half green
        let red = CIImage(color: CIColor(red: 1, green: 0, blue: 0)).cropped(to: CGRect(x: 0, y: 0, width: 640, height: 720))
        let green = CIImage(color: CIColor(red: 0, green: 1, blue: 0)).cropped(to: CGRect(x: 640, y: 0, width: 640, height: 720))
        let source = green.composited(over: red)

        // Top-right quarter of the green half: 320x360 px, should be enlarged 2x to fill the height
        let region = CropRegion(x: 0.75, y: 0, width: 0.25, height: 0.5)
        let output = region.fit(source, into: size)

        #expect(output.extent == CGRect(origin: .zero, size: size))
        // Centered 640 px wide pillar of green, black bars on both sides, no red anywhere
        #expect(pixel(output, size: size, x: 640, y: 10) == (0, 255, 0))
        #expect(pixel(output, size: size, x: 330, y: 710) == (0, 255, 0))
        #expect(pixel(output, size: size, x: 950, y: 360) == (0, 255, 0))
        #expect(pixel(output, size: size, x: 310, y: 360) == (0, 0, 0))
        #expect(pixel(output, size: size, x: 970, y: 360) == (0, 0, 0))
        #expect(pixel(output, size: size, x: 0, y: 0) == (0, 0, 0))
    }

    @Test @MainActor func resetAdjustmentsResetsCrop() async {
        let manager = CameraManager()
        try? await Task.sleep(nanoseconds: 100_000_000)

        manager.cropRegion = CropRegion(x: 0.1, y: 0.1, width: 0.3, height: 0.4)
        manager.resetAdjustments()

        #expect(manager.cropRegion == .full)
    }

    // MARK: - Network Source Tests

    @Test func droidCamAddressParsing() {
        #expect(DroidCamClient(address: "10.0.0.109:4747")?.url.absoluteString == "http://10.0.0.109:4747/video")
        #expect(DroidCamClient(address: "10.0.0.109")?.url.absoluteString == "http://10.0.0.109:4747/video")
        #expect(DroidCamClient(address: " http://10.0.0.5:8080/mjpegfeed ")?.url.absoluteString == "http://10.0.0.5:8080/mjpegfeed")
        #expect(DroidCamClient(address: "") == nil)
    }

    @Test func rotationIsClockwise() {
        let size = CGSize(width: 40, height: 20)
        // Red marker in the top-left corner of a landscape image (CIImage Y=0 is the bottom)
        let marker = CIImage(color: CIColor(red: 1, green: 0, blue: 0)).cropped(to: CGRect(x: 0, y: 10, width: 10, height: 10))
        let image = marker.composited(over: CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: size)))

        let rotated = image.rotated(clockwiseDegrees: 90)
        #expect(rotated.extent == CGRect(x: 0, y: 0, width: 20, height: 40))
        // Clockwise moves the top-left corner to the top-right
        let rotatedSize = rotated.extent.size
        #expect(pixel(rotated, size: rotatedSize, x: 15, y: 5) == (255, 0, 0))
        #expect(pixel(rotated, size: rotatedSize, x: 5, y: 5) == (0, 0, 0))

        #expect(image.rotated(clockwiseDegrees: 0).extent == image.extent)
        #expect(image.rotated(clockwiseDegrees: 360).extent == image.extent)
    }

    // MARK: - Background Blur Tests

    @Test func personMaskIsReusedBetweenRefreshes() throws {
        let blur = BackgroundBlur()
        let image = CIImage(color: .gray).cropped(to: CGRect(x: 0, y: 0, width: 640, height: 360))

        let first = try #require(blur.personMask(in: image, now: 10))
        #expect(blur.personMask(in: image, now: 10.033) === first)
        let refreshed = try #require(blur.personMask(in: image, now: 10.067))
        #expect(refreshed !== first)

        // A rotated source must not get the old outline
        let turned = try #require(blur.personMask(in: image.rotated(clockwiseDegrees: 90), now: 10.07))
        #expect(turned.extent.size == CGSize(width: 360, height: 640))
    }

    // MARK: - Frame Feed Tests

    @Test @MainActor func frameFeedTracksWhetherThereIsAPicture() {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        let feed = FrameFeed()
        #expect(!feed.hasFrame)
        feed.show(buffer)
        #expect(feed.hasFrame)
        feed.show(nil)
        #expect(!feed.hasFrame)
    }
}
