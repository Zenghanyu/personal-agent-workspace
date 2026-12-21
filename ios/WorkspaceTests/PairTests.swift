import XCTest
@testable import Workspace

final class PairTests: XCTestCase {
    private let pin = String(repeating: "a", count: 64)

    func testAddressValidation() throws {
        for host in ["127.0.0.1", "100.64.0.1", "100.127.255.254"] {
            _ = try NodeAddress(endpoint: "https://\(host):17443", pin: pin).checkedURL()
        }
        let invalid = [
            "http://127.0.0.1:17443", "https://127.1:17443", "https://100.63.255.255:17443",
            "https://100.128.0.1:17443", "https://100.64.0.1:17443/other", "https://example.org",
            "https://user@100.64.0.1:17443", "https://100.64.0.1:17443#fragment",
            "https://100.64.0.1:17443?key=value", "https://100.64.0.1:443"
        ]
        for address in invalid {
            XCTAssertThrowsError(try NodeAddress(endpoint: address, pin: pin).checkedURL())
        }
        XCTAssertThrowsError(try NodeAddress(endpoint: "https://127.0.0.1:17443", pin: "abc").checkedURL())
        XCTAssertThrowsError(try Invitation.parse("not an invitation"))
    }

    func testCredentialLifecycle() throws {
        let credential = Credential(account: "tests." + UUID().uuidString)
        defer { try? credential.remove() }
        try credential.save("first")
        try credential.save("updated")
        XCTAssertEqual(try credential.read(), "updated")
        try credential.remove()
        XCTAssertThrowsError(try credential.read())
        try credential.remove()
    }

    #if targetEnvironment(simulator)
    @MainActor
    func testLoopbackPairing() async throws {
        let input = URL.cachesDirectory.appending(path: "WorkspacePairTest.json")
        guard FileManager.default.fileExists(atPath: input.path) else {
            throw XCTSkip("Optional test requires an invitation from a disposable local node")
        }
        let data = try Data(contentsOf: input)
        try FileManager.default.removeItem(at: input)
        let invite = try Invitation.parse(String(decoding: data, as: UTF8.self))
        guard try invite.address.checkedURL().host == "127.0.0.1" else { throw NodeError.invite }
        let suite = "test." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let wrong = NodeAddress(endpoint: invite.endpoint, pin: String(repeating: "0", count: 64))
        do {
            _ = try await Node(wrong).status()
            XCTFail("Accepted a mismatched certificate")
        } catch NodeError.identity {}

        let first = Fleet(defaults: defaults)
        try await first.pair(invite)
        let device = try XCTUnwrap(first.devices.first)
        let node = try Node(device)
        let bearer = try device.credential.read()
        let saved = try XCTUnwrap(defaults.data(forKey: "workspace.pairedDevices.v1"))
        XCTAssertNil(saved.range(of: Data(bearer.utf8)))
        XCTAssertNil(saved.range(of: Data(invite.code.utf8)))
        let restored = Fleet(defaults: defaults)
        await restored.refresh()
        XCTAssertEqual(restored.online[device.id]?.id, device.id)
        do { try await restored.pair(invite); XCTFail("Accepted duplicate") }
        catch NodeError.duplicate {}
        try await restored.unpair(device)
        XCTAssertTrue(restored.devices.isEmpty)
        XCTAssertThrowsError(try device.credential.read())
        do { _ = try await node.status(); XCTFail("Authorized revoked token") }
        catch NodeError.unauthorized {}
        do { try await restored.pair(invite); XCTFail("Reused a spent invitation") }
        catch NodeError.expired {}
    }
    #endif
}
