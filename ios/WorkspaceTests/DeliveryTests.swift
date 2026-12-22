import XCTest
@testable import Workspace

final class DeliveryTests: XCTestCase {
    func testUploadCursorRejectsUntrustedOffsets() throws {
        let cursor = UploadCursor(id: String(repeating: "0", count: 64), offset: 1, complete: false)
        XCTAssertThrowsError(try cursor.check(size: 0))
        XCTAssertThrowsError(try cursor.check(size: 2, previous: cursor, added: 1))
        XCTAssertThrowsError(try UploadCursor(id: "../bad", offset: 0, complete: false).check(size: 1))
        XCTAssertThrowsError(try UploadCursor(id: cursor.id, offset: 1, complete: true).check(size: 2))
    }

    func testForwardBetweenTwoDevices() async throws {
        let source = try disposableInvite("WorkspaceForwardSource.json")
        let destination = try disposableInvite("WorkspaceForwardTarget.json")
        guard source.address != destination.address else { throw NodeError.invite }
        let (from, originKey, _) = try await Node.enroll(source, name: "file-smoke")
        let origin = try Node(from.address, token: originKey)
        let cache = URL.cachesDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let downloads = Downloads(cache: cache)
        defer { try? from.credential.remove(); try? FileManager.default.removeItem(at: cache) }
        do {
            try from.credential.save(originKey)
            let list = try await origin.deliveries()
            let sample = try XCTUnwrap(list.first { $0.name == "Workspace-sample.txt" })
            let local = try await downloads.fetch(sample, device: from) { _ in }
            try await origin.delete("pair")
            try from.credential.remove()

            let (to, destinationKey, _) = try await Node.enroll(destination, name: "file-smoke")
            let target = try Node(to.address, token: destinationKey)
            defer { try? to.credential.remove() }
            do {
                try to.credential.save(destinationKey)
                let name = "Workspace-" + UUID().uuidString + ".txt"
                let interrupted = Task {
                    try await Uploads.send(local, name: name, device: to) { cursor, _ in
                        if cursor.offset > 0 { withUnsafeCurrentTask { $0?.cancel() } }
                    }
                }
                do { try await interrupted.value; XCTFail("A paused upload finished") }
                catch is CancellationError {}
                let unfinished = try await target.deliveries()
                XCTAssertFalse(unfinished.contains { $0.name == name })
                let recorder = ProgressSamples()
                try await Uploads.send(local, name: name, device: to) { state, _ in
                    await recorder.record(state.offset)
                }
                let samples = await recorder.values
                XCTAssertEqual(samples.first, Int64(Uploads.chunkSize))
                XCTAssertEqual(samples.last, sample.size)
                let sent = try await target.deliveries()
                let remote = try XCTUnwrap(sent.first { $0.name == name })
                XCTAssertEqual(remote.sha256, sample.sha256)
                let back = try await downloads.fetch(remote, device: to) { _ in }
                XCTAssertTrue(try Data(contentsOf: back) == Data(contentsOf: local))
                try await Uploads.send(local, name: name, device: to) { state, _ in
                    XCTAssertTrue(state.complete)
                }
                #if targetEnvironment(simulator)
                // Transfer from memory through the same resumable protocol, including
                // a non-zero Data.startIndex and a split inside a UTF-8 sequence.
                let text = String(repeating: "测", count: Uploads.chunkSize) + "📌\n    end"
                let body = Data(("X" + text).utf8).dropFirst()
                let replyName = "Workspace-" + UUID().uuidString + ".md"
                let stopped = Task {
                    try await Uploads.send(.answer(body), name: replyName, device: to) { state, _ in
                        if state.offset > 0 { withUnsafeCurrentTask { $0?.cancel() } }
                    }
                }
                do { try await stopped.value; XCTFail("Expected a paused reply transfer") }
                catch is CancellationError {}
                let partial = try await target.deliveries()
                XCTAssertFalse(partial.contains { $0.name == replyName })
                let progress = ProgressSamples()
                try await Uploads.send(.answer(body), name: replyName, device: to) { state, _ in
                    await progress.record(state.offset)
                }
                let offsets = await progress.values
                XCTAssertEqual(offsets.first, Int64(Uploads.chunkSize))
                let output = try await target.deliveries()
                let result = try XCTUnwrap(output.first { $0.name == replyName })
                let saved = try await downloads.fetch(result, device: to) { _ in }
                XCTAssertEqual(try Data(contentsOf: saved), Data(text.utf8))
                try await Uploads.send(.answer(body), name: replyName, device: to) { state, _ in
                    XCTAssertTrue(state.complete)
                }
                #endif
            } catch {
                try? await target.delete("pair")
                throw error
            }
            try await target.delete("pair")
        } catch {
            try? await origin.delete("pair")
            throw error
        }
    }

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
