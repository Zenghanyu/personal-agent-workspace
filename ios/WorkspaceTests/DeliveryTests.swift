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

    func testPendingUploadValidationAndLegacyPaths() throws {
        let id = String(repeating: "a", count: 64)
        let version = String(repeating: "3", count: 32)
        func item(_ offset: Int64?, revision: String? = nil, expires: Double = 1) -> PendingUpload {
            PendingUpload(id: id, revision: revision ?? version, name: "交付.txt", sha256: id,
                          size: 2, offset: offset, expires: expires)
        }
        try item(nil).validate()
        XCTAssertNil(item(nil).cursor)
        XCTAssertThrowsError(try item(-1).validate())
        XCTAssertThrowsError(try item(3).validate())
        XCTAssertThrowsError(try item(2, expires: .infinity).validate())
        XCTAssertThrowsError(try item(nil, revision: "../" + String(version.dropFirst(3))).validate())
        let resumed = try XCTUnwrap(item(1).cursor)
        XCTAssertEqual(resumed.path, "uploads/" + id + "/" + version)
        XCTAssertEqual(resumed.offer?.name, "交付.txt")
        let legacy = UploadCursor(id: id, offset: 2, complete: false)
        XCTAssertEqual(legacy.path, "uploads/" + id)
        XCTAssertThrowsError(try legacy.check(size: 2, previous: resumed, added: 1))
        XCTAssertThrowsError(try item(2).cursor?.check(size: 2, previous: resumed, added: 1))
        try item(2, revision: String(repeating: "b", count: 32)).cursor?.check(size: 2, previous: resumed, added: 1)
        try UploadCursor(id: id, offset: 2, complete: true).check(size: 2, previous: resumed, added: 1)
    }

    #if targetEnvironment(simulator)
    @MainActor func testPreparePendingUploads() async throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Workspace Upload QA"
        else { throw XCTSkip("Use the dedicated upload simulator and checks.pending_fixture") }
        let fleet = Fleet()
        guard fleet.devices.isEmpty else { throw NodeError.duplicate }
        let invite = try disposableInvite("WorkspacePending.json")
        guard invite.name == "Workspace Upload QA", invite.grants == ["files", "upload"] else { throw NodeError.invite }
        try await fleet.pair(invite)
        let device = try XCTUnwrap(fleet.devices.first)
        XCTAssertTrue(fleet.canManageUploads(device))
        let target = try Node(device)
        func pause(_ name: String, data: Data) async throws {
            let task = Task {
                try await Uploads.send(.answer(data), name: name, device: device) { cursor, _ in
                    if cursor.offset > 0 { withUnsafeCurrentTask { $0?.cancel() } }
                }
            }
            do { try await task.value; XCTFail("Unexpected publication") } catch is CancellationError {}
        }
        let sample = Data(repeating: 65, count: Uploads.chunkSize + 17)
        try await pause("resumed.txt", data: sample)
        let first = try await target.pendingUploads()
        let row = try XCTUnwrap(first.first)
        let cursor = try XCTUnwrap(row.cursor)
        XCTAssertEqual(cursor.offset, Int64(Uploads.chunkSize))
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(repeating: 66, count: sample.count).write(to: file)
        let draft = UploadDraft(url: file, device: device, resuming: cursor)
        XCTAssertEqual(draft.name, "resumed.txt")
        do {
            try await Uploads.send(draft.source, name: draft.name, device: device, resuming: draft.resuming) { _, _ in
                XCTFail("Different bytes must not reach the uploader")
            }
            XCTFail("Wrong same-size source was accepted")
        } catch TransferError.sourceChanged {}
        let unchanged = try await target.pendingUploads()
        XCTAssertEqual(unchanged, first)
        try sample.write(to: file)
        let samples = ProgressSamples()
        try await Uploads.send(draft.source, name: draft.name, device: device, resuming: draft.resuming) { cursor, _ in
            await samples.record(cursor.offset)
        }
        let offsets = await samples.values
        XCTAssertEqual(offsets, [Int64(Uploads.chunkSize), Int64(sample.count), Int64(sample.count)])
        let published = try await target.deliveries()
        XCTAssertEqual(published.first?.sha256, row.sha256)
        let publishedFile = try XCTUnwrap(published.first)
        let tail = try await target.chunk(publishedFile, offset: Int64(Uploads.chunkSize), length: 17)
        XCTAssertEqual(tail, Data(repeating: 65, count: 17))
        try await pause("publish.txt", data: Data("ready".utf8))
        try await pause("discard.txt", data: sample)
        let remaining = try await target.pendingUploads()
        XCTAssertEqual(remaining.map(\.name), ["discard.txt", "publish.txt"])
        try await waitForSimulatorPairings(fleet)
    }
    #endif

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
