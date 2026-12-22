import CoreImage
import Foundation
import ImageIO
import XCTest
@testable import WorkspaceCapture

final class FrameTests: XCTestCase {
    func testProfileLimits() throws {
        XCTAssertNil(CaptureProfile("unknown"))
        let profile = try XCTUnwrap(CaptureProfile("balanced"))
        let portrait = profile.dimensions(1080, 1920)
        XCTAssertEqual(portrait.0, 720)
        XCTAssertEqual(portrait.1, 1280)
        let small = profile.dimensions(640, 480)
        XCTAssertEqual(small.0, 640)
        XCTAssertEqual(small.1, 480)
    }

    func testSyntheticJPEGFrame() throws {
        let encoder = try FrameEncoder(XCTUnwrap(CaptureProfile("economy")))
        let sample = CIImage(color: .blue).cropped(to: CGRect(x: 0, y: 0, width: 96, height: 64))
        let data = try XCTUnwrap(encoder.encode(sample))
        let size = data.prefix(4).reduce(0) { ($0 << 8) + Int($1) }
        XCTAssertEqual(size, data.count - 4)
        let jpeg = Data(data.dropFirst(4))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(image.width, 96)
        XCTAssertEqual(image.height, 64)
    }
}
