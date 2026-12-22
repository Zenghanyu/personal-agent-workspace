import XCTest
@testable import Workspace

final class DeliveryTests: XCTestCase {
    func testUnsafeMetadata() throws {
        let digest = String(repeating: "a", count: 64)
        func file(_ name: String, size: Int64 = 17, hash: String? = nil) -> Delivery {
            Delivery(id: digest, name: name, sha256: hash ?? digest, size: size, modified: 0)
        }
        try file("研究报告 1.pdf").validate()
        for name in [".", "..", ".hidden", "a/b", "a\\b", "line\n", ":", "  ", "\u{202e}evil"] {
            XCTAssertThrowsError(try file(name).validate())
        }
        XCTAssertThrowsError(try file("test", size: -1).validate())
        XCTAssertThrowsError(try file("test", hash: "../example").validate())
    }

    func testResumeAndVerifyFile() async throws {
        let invite = try disposableInvite("WorkspaceFilesTest.json")
        let (device, token, _) = try await Node.enroll(invite, name: "file-smoke")
        let node = try Node(device.address, token: token)
        let cache = URL.cachesDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let downloads = Downloads(cache: cache)
        defer {
            try? device.credential.remove()
            try? FileManager.default.removeItem(at: cache)
        }
        do {
            try device.credential.save(token)
            let files = try await node.deliveries()
            let file = try XCTUnwrap(files.first { $0.name == "Workspace-sample.txt" })
            let same = try XCTUnwrap(files.first { $0.name == "Workspace-copy.txt" })
            XCTAssertEqual(file.sha256, same.sha256)
            let task = Task {
                try await downloads.fetch(file, device: device) { count in
                    if count == Downloads.chunkSize { withUnsafeCurrentTask { $0?.cancel() } }
                }
            }
            do {
                _ = try await task.value
                XCTFail("Cancellation should leave a partial file")
            } catch is CancellationError {}
            let partial = try await downloads.partialSize(file, device: device)
            XCTAssertEqual(partial, Int64(Downloads.chunkSize))
            let recorder = ProgressSamples()
            let url = try await downloads.fetch(file, device: device) { await recorder.record($0) }
            let samples = await recorder.values
            XCTAssertEqual(samples.first, partial)
            XCTAssertEqual(samples.last, file.size)
            XCTAssertEqual(try Downloads.checksum(url), file.sha256)
            XCTAssertEqual(url.lastPathComponent, file.name)
            let duplicate = try await downloads.fetch(same, device: device) { _ in }
            let manager = FileManager.default
            let left = try manager.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber
            let right = try manager.attributesOfItem(atPath: duplicate.path)[.systemFileNumber] as? NSNumber
            XCTAssertNotNil(left)
            XCTAssertEqual(left, right)
            XCTAssertEqual(duplicate.lastPathComponent, same.name)
            await downloads.clear(device)
            XCTAssertFalse(manager.fileExists(atPath: url.path))
            let wrong = Delivery(id: file.id, name: file.name, sha256: String(repeating: "0", count: 64),
                                 size: file.size, modified: file.modified)
            do {
                _ = try await downloads.fetch(wrong, device: device) { _ in }
                XCTFail("Accepted corrupt bytes")
            } catch NodeError.integrity {}
            let remaining = try await downloads.partialSize(wrong, device: device)
            XCTAssertEqual(remaining, 0)
        } catch {
            try? await node.delete("pair")
            throw error
        }
        try await node.delete("pair")
    }
}

private actor ProgressSamples {
    var values: [Int64] = []
    func record(_ value: Int64) { values.append(value) }
}
