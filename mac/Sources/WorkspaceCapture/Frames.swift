import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import ScreenCaptureKit

struct CaptureProfile {
    let maxEdge: Int
    let rate: Int32
    let quality: Double

    init?(_ name: String) {
        switch name {
        case "economy": (maxEdge, rate, quality) = (768, 3, 0.48)
        case "balanced": (maxEdge, rate, quality) = (1280, 6, 0.66)
        case "detail": (maxEdge, rate, quality) = (1920, 8, 0.77)
        default: return nil
        }
    }

    func dimensions(_ width: Int, _ height: Int) -> (Int, Int) {
        let scale = min(1.0, Double(maxEdge) / Double(max(1, width, height)))
        return (max(1, Int(Double(width) * scale)), max(1, Int(Double(height) * scale)))
    }

    func configuration(for display: SCDisplay) -> SCStreamConfiguration {
        let value = SCStreamConfiguration()
        (value.width, value.height) = dimensions(display.width, display.height)
        value.minimumFrameInterval = CMTime(value: 1, timescale: rate)
        value.queueDepth = 3
        value.showsCursor = true
        value.capturesAudio = false
        value.pixelFormat = kCVPixelFormatType_32BGRA
        return value
    }
}

final class FrameEncoder {
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let rgb = CGColorSpace(name: CGColorSpace.sRGB)!
    private let compression = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
    private let profile: CaptureProfile

    init(_ profile: CaptureProfile) { self.profile = profile }

    func encode(_ image: CIImage) -> Data? {
        guard let jpeg = context.jpegRepresentation(of: image, colorSpace: rgb,
                                                     options: [compression: profile.quality]),
              !jpeg.isEmpty, jpeg.count <= 4 * 1024 * 1024 else { return nil }
        var length = UInt32(jpeg.count).bigEndian
        var frame = withUnsafeBytes(of: &length) { Data($0) }
        frame.append(jpeg)
        return frame
    }
}

final class FrameOutput: NSObject, SCStreamOutput, SCStreamDelegate {
    private let encoder: FrameEncoder
    init(_ profile: CaptureProfile) { encoder = FrameEncoder(profile) }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        // Do not persist frame content or system error details.
        exit(75)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        autoreleasepool {
            guard type == .screen, buffer.isValid,
                  let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false)
                    as? [[SCStreamFrameInfo: Any]],
                  let status = attachments.first?[.status] as? Int else { return }
            // Do not keep streaming a locked or unavailable display.
            if status == SCFrameStatus.blank.rawValue || status == SCFrameStatus.stopped.rawValue { exit(75) }
            guard status == SCFrameStatus.complete.rawValue, let pixels = buffer.imageBuffer,
                  let packet = encoder.encode(CIImage(cvPixelBuffer: pixels)) else { return }
            do { try FileHandle.standardOutput.write(contentsOf: packet) }
            catch { exit(0) }
        }
    }
}
