import Foundation
import os.log

private let logger = Logger(subsystem: "com.jakespurlock.Celluloid", category: "GoProLens")

/// The GoPro digital lens. Raw values are the camera's own numbers, which the livestream lens
/// and the USB webcam field of view happen to share.
enum GoProLens: Int, CaseIterable, Identifiable {
    case wide = 0
    case linear = 4
    case superView = 3

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .wide: return "Wide"
        case .linear: return "Linear"
        case .superView: return "SuperView"
        }
    }
}

/// A GoPro on USB runs as a webcam on its own little network: the Mac is x.x.x.5x and the camera x.x.x.51
enum GoProUSB {
    static func cameraAddress() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let addr = pointer.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let ip = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            // GoPro USB networks are 172.20.1xx.xx – 172.29.1xx.xx
            guard ip >> 24 == 172, (20...29).contains((ip >> 16) & 0xFF) else { continue }
            return "172.\((ip >> 16) & 0xFF).\((ip >> 8) & 0xFF).51"
        }
        return nil
    }

    /// Restart the webcam with the new lens; the GoPro Webcam extension picks the stream back up
    static func setLens(_ lens: GoProLens, completion: @escaping (String?) -> Void) {
        guard let camera = cameraAddress() else {
            completion("GoPro USB network not found")
            return
        }
        let base = "http://\(camera):8080/gopro/webcam"
        get("\(base)/stop") { _ in
            get("\(base)/start?fov=\(lens.rawValue)") { ok in
                logger.info("USB lens \(lens.title, privacy: .public): \(ok ? "ok" : "failed", privacy: .public)")
                completion(ok ? nil : "The GoPro did not accept the lens change")
            }
        }
    }

    private static func get(_ url: String, completion: @escaping (Bool) -> Void) {
        guard let url = URL(string: url) else { return completion(false) }
        var request = URLRequest(url: url)
        request.timeoutInterval = 5
        URLSession.shared.dataTask(with: request) { _, response, error in
            completion(error == nil && (response as? HTTPURLResponse)?.statusCode == 200)
        }.resume()
    }
}
