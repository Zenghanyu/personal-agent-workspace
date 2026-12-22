import XCTest
import UserNotifications
@testable import Workspace

final class DeliveryCatalogTests: XCTestCase {
    private let manager = FileManager.default
    private func device(_ selector: String) -> Device {
        Device(id: UUID().uuidString, name: "Private QA Mac", role: "primary", platform: "Darwin",
               client: String(repeating: selector, count: 24),
               address: .init(endpoint: "https://127.0.0.1:18339", pin: String(repeating: "c", count: 64)),
               grants: ["files"])
    }

    private func file(_ char: String, name: String = "内部文件.pdf") -> Delivery {
        Delivery(id: String(repeating: char, count: 64), name: name, sha256: String(repeating: "4", count: 64),
                 size: 1000, modified: 50)
    }

    #if targetEnvironment(simulator)
    @MainActor func testPrepareFileSimulator() async throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Workspace Files QA" else {
            throw XCTSkip("Optional simulator fixture")
        }
        let state = Fleet()
        if let first = state.devices.first {
            guard state.devices.count == 1, first.name == "Workspace Files QA",
                  try first.address.checkedURL().host == "127.0.0.1",
                  first.grants == ["files"] else { throw NodeError.identity }
            await Downloads.shared.clear(first)
            return
        }
        let invite = try disposableInvite("WorkspaceFilesUI.json")
        guard try invite.address.checkedURL().host == "127.0.0.1",
              invite.name == "Workspace Files QA", invite.grants == ["files"] else { throw NodeError.invite }
        try await state.pair(invite)
        XCTAssertEqual(state.devices.count, 1)
    }
    #endif

    func testExistingFilesAreSilentAndOnlyOneSummaryPerBatch() throws {
        let old = DeliveryCatalog(files: [file("a")], checked: Date())
        let fresh = DeliveryCatalog(files: [file("b"), file("c", name: "Other.pdf")], checked: Date())
        let mac = device("a")
        XCTAssertNil(old.arrival(since: nil, on: mac))
        XCTAssertNil(old.arrival(since: old, on: mac))
        let notice = try XCTUnwrap(fresh.arrival(since: old, on: mac))
        XCTAssertTrue(notice.title.contains("2"))
        XCTAssertNil(notice.reminderDelay(now: 0))
        let content = notice.notification(showSource: false).content
        let envelope = content.title + content.body + "\(content.userInfo)"
        for text in [mac.name, fresh.files[0].name, fresh.files[0].id, fresh.files[0].sha256] {
            XCTAssertFalse(envelope.contains(text))
        }
        XCTAssertEqual(RequestRoute(key: notice.route.key), notice.route)
        XCTAssertEqual(fresh.locate(notice.route, on: mac), fresh.files[0])
        XCTAssertNil(fresh.locate(notice.route, on: device("b")))
        XCTAssertNil(old.locate(notice.route, on: mac))
        XCTAssertNil(RequestRoute(key: String(notice.route.key.dropLast())))
        XCTAssertNil(RequestRoute(key: notice.route.key.replacingOccurrences(of: ".delivery.", with: ".review.")))
        var state = NoticeSnapshot(clients: [mac.client], checkedReviews: [], checkedJobs: [],
                                   requests: [], offline: [], jobs: [], deliveries: [notice], fileClients: [mac.client])
        var ledger = NoticeLedger()
        XCTAssertEqual(ledger.reconcile(state, includeResults: false, includeOffline: false), [notice])
        ledger.mark(notice.route)
        XCTAssertEqual(ledger.reconcile(state, includeResults: false, includeOffline: false), [])
        XCTAssertFalse(state.hasEnded(notice.route))
        state.fileClients = []
        XCTAssertTrue(state.hasEnded(notice.route))
    }

    func testProtectedOfflineIndexDoesNotCrossPairingsAndIsPurged() async throws {
        let folder = URL.cachesDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? manager.removeItem(at: folder) }
        let cache = Downloads(cache: folder)
        let index = DeliveryCatalog(files: [file("f")], checked: Date(timeIntervalSinceReferenceDate: 20))
        let a = device("a")
        var b = device("b")
        try await cache.remember(index, on: a)
        let afterRestart = Downloads(cache: folder)
        let restored = await afterRestart.catalog(a)
        XCTAssertEqual(restored, index)
        let other = await afterRestart.catalog(b)
        XCTAssertNil(other)
        b.grants = []
        do {
            try await cache.remember(index, on: b)
            XCTFail("Retained an unauthorized index")
        } catch NodeError.forbidden {}
        let parent = folder.appending(path: "Catalogs", directoryHint: .isDirectory)
        let json = try XCTUnwrap(manager.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil).first)
        XCTAssertFalse(json.lastPathComponent.contains(a.client))
        XCTAssertEqual(try parent.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        let stored = try JSONSerialization.jsonObject(with: Data(contentsOf: json)) as? [String: Any]
        XCTAssertEqual(Set(stored?.keys.map { $0 } ?? []), ["files", "checked"])
        XCTAssertThrowsError(try DeliveryCatalog.check([file("f"), file("f")]))
        let unsafe = DeliveryCatalog(files: [file("f", name: "../private")], checked: Date())
        try JSONEncoder().encode(unsafe).write(to: json)
        let rejected = await afterRestart.catalog(a)
        XCTAssertNil(rejected)
        await cache.clear(a)
        XCTAssertFalse(manager.fileExists(atPath: json.path))
    }

    func testPhotoChecksFileTypeSizeAndContentBeforePermissionRequest() throws {
        let dir = URL.cachesDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try manager.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: dir) }
        XCTAssertFalse(PhotoExport.supports("example.png.exe"))
        let sample = try XCTUnwrap(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
        let url = dir.appending(path: "photo.png")
        try sample.write(to: url)
        let digest = try Downloads.checksum(url)
        let good = Delivery(id: digest, name: "photo.png", sha256: digest, size: Int64(sample.count), modified: 0)
        try PhotoExport.validate(url, file: good)
        let wrong = Delivery(id: digest, name: "photo.png", sha256: String(repeating: "a", count: 64),
                             size: Int64(sample.count), modified: 0)
        XCTAssertThrowsError(try PhotoExport.validate(url, file: wrong))
        let renamed = dir.appending(path: "photo.jpg")
        try sample.write(to: renamed)
        XCTAssertThrowsError(try PhotoExport.validate(renamed, file: .init(id: digest, name: "photo.jpg",
            sha256: digest, size: Int64(sample.count), modified: 0)))
        try Data("not a photo".utf8).write(to: url)
        XCTAssertThrowsError(try PhotoExport.validate(url, file: good))
    }

    @MainActor func testSyncRestartOfflineReuseAndRevocation() async throws {
        let invite = try disposableInvite("WorkspaceCatalogTest.json")
        guard try invite.address.checkedURL().host == "127.0.0.1", invite.grants == ["files"] else {
            throw NodeError.invite
        }
        let id = UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: id))
        defer { preferences.removePersistentDomain(forName: id) }
        preferences.set(true, forKey: "workspace.notify")
        preferences.set(true, forKey: "workspace.notifyFiles")
        let fleet = Fleet(defaults: preferences)
        try await fleet.pair(invite)
        let source = try XCTUnwrap(fleet.devices.first)
        defer { try? source.credential.remove() }
        do {
            XCTAssertTrue(fleet.arrivals.isEmpty)
            let record = try XCTUnwrap(fleet.deliveries[source.client]?.files.first { $0.name == "Workspace-sample.txt" })
            let restored = Fleet(defaults: preferences)
            await restored.restoreFiles(source)
            XCTAssertEqual(restored.deliveries[source.client]?.files, fleet.deliveries[source.client]?.files)
            let path = try await Downloads.shared.fetch(record, device: source) { _ in }
            let route = record.noticeRoute(for: source)
            restored.openNotice(route)
            XCTAssertEqual(restored.selection, 2)
            XCTAssertEqual(restored.openedDelivery, route)
            let node = try Node(source)
            try await node.delete("pair")
            // The offline client can verify its last download. It must purge it on learning of revocation.
            let local = try await Downloads.shared.fetch(record, device: source) { _ in }
            XCTAssertEqual(local, path)
            await restored.refresh(source)
            XCTAssertFalse(restored.canReadFiles(source))
            XCTAssertNil(restored.openedDelivery)
            XCTAssertNil(restored.deliveries[source.client])
            let remaining = await Downloads.shared.catalog(source)
            XCTAssertNil(remaining)
            XCTAssertFalse(manager.fileExists(atPath: path.path))
        } catch {
            try? await Node(source).delete("pair")
            await Downloads.shared.clear(source)
            throw error
        }
    }
}
