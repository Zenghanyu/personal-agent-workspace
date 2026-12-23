import XCTest
import CryptoKit
@testable import Workspace

final class DeviceCopyTests: XCTestCase {
    private let id = UUID().uuidString.lowercased()
    private let key = String(repeating: "a", count: 64)
    private let checksum = String(repeating: "b", count: 64)
    private let slot = String(repeating: "c", count: 64)

    func testPublicPeerExportOmitsAllPairingSecrets() throws {
        let der = Data(repeating: 77, count: 225)
        let pin = SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
        let address = NodeAddress(endpoint: "https://127.0.0.1:17478", pin: pin)
        let host = Device(id: id, name: "Private Name", role: "host", platform: "Linux",
                          client: String(key.prefix(24)), address: address, grants: ["files", "upload"])
        let publicData = try JSONEncoder().encode(LinkIdentity(host, certificate: der))
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: publicData) as? [String: Any])
        XCTAssertEqual(Set(payload.keys), ["id", "address", "port", "certificate"])
        XCTAssertEqual(payload["address"] as? String, "127.0.0.1")
        XCTAssertFalse(String(decoding: publicData, as: UTF8.self).contains(host.client))
        XCTAssertThrowsError(try LinkIdentity(host, certificate: Data(repeating: 71, count: 225)))
        XCTAssertThrowsError(try LinkWindow(nonce: String(key.prefix(32)), purpose: .cache,
                                            seconds: 121, submitted: false).checked())
    }

    func testPendingLinkRequiresSameDeviceCertificateAndEndpointAfterReopening() throws {
        func server(_ name: String, _ pin: String, _ port: Int) -> Device {
            let address = NodeAddress(endpoint: "https://127.0.0.1:\(port)", pin: pin)
            return Device(id: name, name: "Server", role: "host", platform: "Linux",
                          client: String(key.prefix(24)), address: address, grants: ["chat"])
        }
        let host = server(id, checksum, 17478)
        var request = LinkWindow(nonce: String(key.prefix(32)), purpose: .coordinator,
                                 seconds: 120, submitted: true)
        XCTAssertThrowsError(try request.checked())
        request.marker = host.cacheMarker
        XCTAssertThrowsError(try request.checked())
        request.endpoint = host.address.endpoint
        XCTAssertTrue(try request.checked().matches(host))
        XCTAssertFalse(request.matches(server(id, checksum, 17479)))
        XCTAssertFalse(request.matches(server(id, slot, 17478)))
        XCTAssertFalse(request.matches(server(UUID().uuidString.lowercased(), checksum, 17478)))
        XCTAssertThrowsError(try LinkWindow(nonce: request.nonce, purpose: .cache, seconds: 0,
                                            submitted: false).checked())
    }

    func testAutomaticRecoveryRetainsLegacySendingAndChecksDeadline() throws {
        func read(_ body: String) throws -> SendingState {
            try JSONDecoder().decode(SendingState.self, from: Data(body.utf8)).checked()
        }
        XCTAssertTrue(try read(#"{"state":"sending","issue":null}"#).active)
        XCTAssertFalse(try read(#"{"state":"failed","issue":"receiver_offline"}"#).active)
        let waiting = try read(#"{"state":"waiting","issue":"receiver_offline","expires":120,"retryAt":60}"#)
        XCTAssertTrue(waiting.active)
        XCTAssertEqual(waiting.expires, 120)
        XCTAssertThrowsError(try read(#"{"state":"waiting"}"#))
        XCTAssertThrowsError(try read(#"{"state":"waiting","expires":0,"retryAt":-1}"#))
        XCTAssertThrowsError(try read(#"{"state":"inactive"}"#))
    }

    func testMetadataAndMatching() throws {
        let address = NodeAddress(endpoint: "https://127.0.0.1:17468", pin: key)
        let source = Device(id: id, name: "Mac", role: "primary", platform: "Darwin",
                            client: String(key.prefix(24)), address: address, grants: ["files"])
        let original = Delivery(id: key, name: "test", sha256: checksum, size: 12, modified: 1)
        let cache = CachedOrigin(source: id, original: key, expires: 200)
        let good = Delivery(id: slot, name: "test", sha256: checksum, size: 12, modified: 20, cache: cache)
        try good.validate()
        XCTAssertTrue(cache.matches(original, from: source, copy: good, now: 100))
        XCTAssertFalse(cache.matches(original, from: source, copy: good, now: 200))
        let renamed = Delivery(id: key, name: "other", sha256: checksum, size: 12, modified: 1)
        XCTAssertFalse(cache.matches(renamed, from: source, copy: good, now: 100))
        var bad = good
        bad.cache = CachedOrigin(source: id, original: "../private", expires: 200)
        XCTAssertThrowsError(try bad.validate())
        bad.cache = CachedOrigin(source: id, original: key, expires: 2)
        XCTAssertThrowsError(try bad.validate())
        let invalid = CacheRecord(id: slot, source: id, original: key, name: "test", sha256: checksum, size: 12,
                                  offset: 10, days: 7, expires: 200, complete: true, ticket: slot)
        XCTAssertThrowsError(try invalid.validate())
        let valid = CacheRecord(id: slot, source: id, original: key, name: "test", sha256: checksum, size: 12,
                                offset: 4, days: 7, expires: 200, complete: false, ticket: slot)
        try valid.validate()
        XCTAssertTrue(valid.matches(original, from: source))
        XCTAssertFalse(valid.matches(renamed, from: source))
    }

    #if targetEnvironment(simulator)
    @MainActor func testPrepareLinkDevices() async throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Workspace Link Setup QA" else {
            throw XCTSkip("Dedicated desktop inbox simulator required")
        }
        let fleet = Fleet()
        for (name, filename, grants) in [
            ("QA Computer", "LinkOrigin.json", ["files", "resume", "sessions"]),
            ("QA Server", "LinkTarget.json", ["chat", "files", "upload"])
        ] {
            if !fleet.devices.contains(where: { $0.name == name }) {
                let invite = try disposableInvite(filename)
                guard invite.name == name, invite.grants == grants,
                      try invite.address.checkedURL().host == "127.0.0.1" else { throw NodeError.invite }
                try await fleet.pair(invite)
            }
        }
        guard fleet.devices.count == 2,
              fleet.devices.allSatisfy({ (try? $0.address.checkedURL().host) == "127.0.0.1" })
        else { throw NodeError.identity }
        await fleet.refresh()
        let source = try XCTUnwrap(fleet.devices.first { $0.role == "primary" })
        let target = try XCTUnwrap(fleet.devices.first { $0.role == "host" })
        let fresh = try await Node(target).publicPeer(target, purpose: .cache)
        XCTAssertTrue(fresh.certificate.hasPrefix("-----BEGIN CERTIFICATE-----\n"))
        XCTAssertEqual(fleet.online[source.id]?.peerSetup, true)
        XCTAssertEqual(fleet.online[source.id]?.cacheTargets, [])
        XCTAssertEqual(fleet.online[source.id]?.planTargets, [])
    }

    @MainActor func testPrepareCacheDevices() async throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Workspace Cache QA" else {
            throw XCTSkip("Only prepare the dedicated cache simulator")
        }
        let fleet = Fleet()
        for (name, filename, grants) in [("Workspace Cache QA", "CacheOrigin.json", ["files"]),
                                        ("QA VPS", "CacheTarget.json", ["files", "upload"])] {
            if !fleet.devices.contains(where: { $0.name == name }) {
                let invite = try disposableInvite(filename)
                guard invite.name == name, invite.grants == grants,
                      try invite.address.checkedURL().host == "127.0.0.1" else { throw NodeError.invite }
                try await fleet.pair(invite)
            }
        }
        guard fleet.devices.count == 2, fleet.devices.allSatisfy({ (try? $0.address.checkedURL().host) == "127.0.0.1" }) else {
            throw NodeError.invite
        }
        await fleet.refresh()
        let origin = try XCTUnwrap(fleet.devices.first { $0.role == "primary" })
        let target = try XCTUnwrap(fleet.devices.first { $0.role == "host" })
        XCTAssertEqual(fleet.cacheTargets(from: origin), [target])
        XCTAssertEqual(fleet.online[origin.id]?.transferRecovery, true)
        let item = try XCTUnwrap(fleet.deliveries[origin.client]?.files.first)
        XCTAssertEqual(item.name,"Workspace-Relay.txt")
        XCTAssertGreaterThan(item.size, Int64(2 * Downloads.chunkSize))
        let downloaded = await Downloads.shared.downloaded(item, device: origin)
        XCTAssertFalse(downloaded)
        let receiver = try Node(target)
        for old in try await receiver.copies() {
            guard old.matches(item, from: origin), old.name == "Workspace-Relay.txt",
                  origin.name == "Workspace Cache QA", target.name == "QA VPS" else { throw NodeError.identity }
            try await receiver.removeCopy(old.id)
        }
        await Downloads.shared.clear(target)
        let copies = try await receiver.copies()
        XCTAssertTrue(copies.isEmpty)
    }
    #endif
}
