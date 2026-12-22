import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

struct ScreenIndex: Decodable {
    struct Display: Decodable, Identifiable, Hashable {
        let id: UInt32
        let width, height: Int
        let primary: Bool
    }
    let permitted: Bool
    let displays: [Display]
}

enum ScreenProfile: String, CaseIterable, Hashable {
    case economy, balanced, detail
    var title: String {
        switch self {
        case .economy: "节省流量"
        case .balanced: "均衡"
        case .detail: "清晰"
        }
    }
    var longestSide: Int {
        switch self {
        case .economy: 768
        case .balanced: 1280
        case .detail: 1920
        }
    }
}

extension Node {
    func screens() async throws -> ScreenIndex {
        let index: ScreenIndex = try await get("displays")
        guard index.displays.count <= 32, Set(index.displays.map(\.id)).count == index.displays.count,
              index.displays.allSatisfy({ $0.id > 0 && (1...65535).contains($0.width) && (1...65535).contains($0.height) })
        else { throw NodeError.reply }
        return index
    }

    func viewScreen(_ display: ScreenIndex.Display, profile: ScreenProfile) throws -> URLSessionWebSocketTask {
        let socket = try stream("displays/\(display.id)/stream", query: [
            URLQueryItem(name: "profile", value: profile.rawValue)
        ])
        socket.maximumMessageSize = 4 * 1024 * 1024
        socket.resume()
        return socket
    }
}

enum ScreenDecoder {
    static func read(_ data: Data, profile: ScreenProfile) throws -> UIImage {
        guard data.count <= 4 * 1024 * 1024,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetType(source) as String? == UTType.jpeg.identifier,
              CGImageSourceGetCount(source) == 1,
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int,
              let height = info[kCGImagePropertyPixelHeight] as? Int,
              min(width, height) > 0, max(width, height) <= profile.longestSide,
              CGImageSourceGetStatus(source) == .statusComplete,
              let image = CGImageSourceCreateImageAtIndex(source, 0,
                  [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else { throw NodeError.reply }
        return UIImage(cgImage: image)
    }

    static func next(_ socket: URLSessionWebSocketTask, profile: ScreenProfile) async throws -> UIImage {
        guard case .data(let data) = try await socket.receive() else { throw NodeError.reply }
        return try read(data, profile: profile)
    }
}

@MainActor
final class ScreenFeed: ObservableObject {
    @Published private(set) var frame: UIImage?
    @Published private(set) var errorMessage: String?
    private var socket: URLSessionWebSocketTask?

    func stop() {
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
        frame = nil
        errorMessage = nil
    }

    func watch(_ display: ScreenIndex.Display, device: Device, profile: ScreenProfile) async {
        stop()
        do {
            try Task.checkCancellation()
            let node = try Node(device)
            let link = try node.viewScreen(display, profile: profile)
            socket = link
            defer { link.cancel(with: .normalClosure, reason: nil) }
            try await withTaskCancellationHandler {
                while !Task.isCancelled && link === socket {
                    let next = try await ScreenDecoder.next(link, profile: profile)
                    guard !Task.isCancelled, link === socket else { return }
                    frame = next
                }
            } onCancel: {
                link.cancel(with: .goingAway, reason: nil)
            }
        } catch {
            guard !Task.isCancelled else { return }
            stop()
            errorMessage = device.platform == "Windows"
                ? "观看已结束。请确认电脑在线且已解锁，并在电脑上允许本次观看。每次最多 10 分钟。"
                : "观看已结束。请确认 Mac 在线、屏幕录制权限生效，且没有其他设备正在观看。"
        }
    }
}
