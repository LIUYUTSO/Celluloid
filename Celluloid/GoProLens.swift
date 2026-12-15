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

    /// The lens can't change while the webcam runs (HTTP 500), so: stop the webcam, set the
    /// webcam lens setting (43), then start it again at 1080p with that lens.
    /// The Mac's capture session picks the USB video back up.
    static func setLens(_ lens: GoProLens, completion: @escaping (String?) -> Void) {
        guard let camera = cameraAddress() else {
            completion("GoPro USB network not found")
            return
        }
        let base = "http://\(camera):8080/gopro"
        get("\(base)/webcam/stop") { _ in
            get("\(base)/camera/setting?setting=43&option=\(lens.rawValue)") { setCode in
                get("\(base)/webcam/start?res=12&fov=\(lens.rawValue)") { startCode in
                    logger.info("USB lens \(lens.title, privacy: .public): set HTTP \(setCode), start HTTP \(startCode)")
                    if setCode == 0 || startCode == 0 {
                        completion("Can't reach the GoPro: allow A CAM under Privacy & Security → Local Network")
                    } else if setCode == 200 && startCode == 200 {
                        completion(nil)
                    } else {
                        completion("The GoPro did not accept the lens change")
                    }
                }
            }
        }
    }

    /// HTTP status, or 0 when the request never got an answer
    private static func get(_ url: String, completion: @escaping (Int) -> Void) {
        guard let url = URL(string: url) else { return completion(0) }
        var request = URLRequest(url: url)
        request.timeoutInterval = 5
        URLSession.shared.dataTask(with: request) { _, response, _ in
            completion((response as? HTTPURLResponse)?.statusCode ?? 0)
        }.resume()
    }
}
