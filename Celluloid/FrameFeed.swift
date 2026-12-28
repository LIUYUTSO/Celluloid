//
//  FrameFeed.swift
//  Celluloid
//

import SwiftUI
import AppKit
import Combine
import CoreVideo

/// Hands rendered frames straight to the layers showing them. Frames stay on the GPU and don't
/// invalidate any SwiftUI view; only the first frame and the loss of the picture do.
@MainActor
final class FrameFeed: ObservableObject {
    @Published private(set) var hasFrame = false

    private(set) var current: CVPixelBuffer?
    private let views = NSHashTable<FrameLayerView>.weakObjects()

    func show(_ buffer: CVPixelBuffer?) {
        current = buffer
        if hasFrame != (buffer != nil) {
            hasFrame = buffer != nil
        }
        for view in views.allObjects {
            view.show(buffer)
        }
    }

    fileprivate func attach(_ view: FrameLayerView) {
        views.add(view)
        view.show(current)
    }
}

/// Shows a feed's frames, fitted without stretching
struct FrameFeedView: NSViewRepresentable {
    let feed: FrameFeed
    var mirrored = false

    func makeNSView(context: Context) -> FrameLayerView {
        let view = FrameLayerView()
        view.mirrored = mirrored
        feed.attach(view)
        return view
    }

    func updateNSView(_ view: FrameLayerView, context: Context) {
        view.mirrored = mirrored
    }
}

final class FrameLayerView: NSView {
    private let frameLayer = CALayer()

    var mirrored = false {
        didSet {
            guard mirrored != oldValue else { return }
            withoutAnimation { frameLayer.setAffineTransform(CGAffineTransform(scaleX: mirrored ? -1 : 1, y: 1)) }
        }
    }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        frameLayer.contentsGravity = .resizeAspect
        layer?.addSublayer(frameLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ buffer: CVPixelBuffer?) {
        withoutAnimation {
            frameLayer.contents = buffer.flatMap { CVPixelBufferGetIOSurface($0)?.takeUnretainedValue() }
        }
    }

    override func layout() {
        super.layout()
        withoutAnimation {
            frameLayer.bounds = CGRect(origin: .zero, size: bounds.size)
            frameLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        }
    }

    // Clicks and window drags belong to the SwiftUI views around the picture
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func withoutAnimation(_ change: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        change()
        CATransaction.commit()
    }
}
