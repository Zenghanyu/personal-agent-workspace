import UIKit
import XCTest
@testable import Workspace

final class ScreenTests: XCTestCase {
    @MainActor
    func testDecodeLimits() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: 900, height: 300), format: format).image { renderer in
            UIColor.blue.setFill()
            renderer.fill(CGRect(x: 0, y: 0, width: 900, height: 300))
        }
        let good = try XCTUnwrap(image.jpegData(compressionQuality: 0.7))
        XCTAssertEqual(try ScreenDecoder.read(good, profile: .balanced).size.width, 900)
        XCTAssertThrowsError(try ScreenDecoder.read(good, profile: .economy))
        XCTAssertThrowsError(try ScreenDecoder.read(try XCTUnwrap(image.pngData()), profile: .detail))
        XCTAssertThrowsError(try ScreenDecoder.read(Data(repeating: 0, count: 4 * 1024 * 1024 + 1), profile: .detail))
        XCTAssertThrowsError(try ScreenDecoder.read(Data(good.prefix(16)), profile: .balanced))
    }

    #if targetEnvironment(simulator)
    @MainActor
    func testSyntheticWSSFrames() async throws {
        let invite = try disposableInvite("WorkspaceScreenTest.json")
        guard invite.name == "ScreenTest" && invite.grants == ["screen"] else { throw NodeError.invite }
        let (device, token, _) = try await Node.enroll(invite, name: "screen-smoke")
        let node = try Node(device.address, token: token)
        defer { try? device.credential.remove() }
        do {
            try device.credential.save(token)
            let index = try await node.screens()
            XCTAssertTrue(index.permitted)
            let display = try XCTUnwrap(index.displays.first)
            XCTAssertEqual(display.id, 42)
            let feed = ScreenFeed()
            let watch = Task { await feed.watch(display, device: device, profile: .balanced) }
            defer { watch.cancel(); feed.stop() }
            for _ in 0..<100 {
                if feed.frame != nil || feed.errorMessage != nil { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            let first = try XCTUnwrap(feed.frame)
            XCTAssertEqual(first.size, CGSize(width: 480, height: 300))
            for _ in 0..<40 {
                if feed.frame !== first { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertNotNil(feed.frame)
            XCTAssertFalse(feed.frame === first)
            XCTAssertNil(feed.errorMessage)
            feed.stop()
            watch.cancel()
            await watch.value
            XCTAssertNil(feed.frame)
        } catch {
            try? await node.delete("pair")
            throw error
        }
        try await node.delete("pair")
    }
    #endif
}
