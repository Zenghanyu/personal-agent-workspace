import XCTest
@testable import Workspace

func disposableInvite(_ file: String) throws -> Invitation {
    let source = URL.cachesDirectory.appending(path: file)
    guard FileManager.default.fileExists(atPath: source.path) else {
        throw XCTSkip("Optional live test requires a disposable node invitation in \(file)")
    }
    let data = try Data(contentsOf: source)
    try FileManager.default.removeItem(at: source)
    let invite = try Invitation.parse(String(decoding: data, as: UTF8.self))
    let host = try invite.address.checkedURL().host
    #if targetEnvironment(simulator)
    guard host == "127.0.0.1" else { throw NodeError.invite }
    #else
    guard host?.hasPrefix("100.") == true else { throw NodeError.invite }
    #endif
    return invite
}

final class HostTests: XCTestCase {
    @MainActor
    func testApproveDisconnectAndRejoin() async throws {
        let invite = try disposableInvite("WorkspaceHostTest.json")
        let wrong = NodeAddress(endpoint: invite.endpoint, pin: String(repeating: "0", count: 64))
        do {
            _ = try await Node(wrong).status()
            XCTFail("Accepted an unrecognized device certificate")
        } catch NodeError.identity {}
        let suite = "test." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fleet = Fleet(defaults: defaults)
        try await fleet.pair(invite)
        let device = try XCTUnwrap(fleet.host)
        do {
            let text = "Reply only with IOS_RETURN. Do not use tools."
            guard case let .send(_, thread) = try await fleet.route(text, from: Conversation())
            else { return XCTFail("A normal chat must not offer a deferred session") }
            fleet.conversation = thread
            XCTAssertEqual(thread.deviceID, device.id)
            let input = Submission(thread: thread.thread, prompt: text, ref: nil, mode: .assisted, automatic: [])
            let receipt = try await Node(device).submit(input)
            XCTAssertEqual(receipt.state, "waiting")
            _ = try await Node(device).update(receipt.id, approve: true)
            // Discard the HTTP connection and reload from preferences and the Keychain.
            Node.forgetConnections(to: device.address)
            let restored = Fleet(defaults: defaults)
            XCTAssertEqual(restored.conversation, thread)
            let again = try Node(XCTUnwrap(restored.host))
            let reissued = try await again.submit(input)
            XCTAssertEqual(reissued.id, receipt.id)
            for _ in 0..<75 {
                if try await !again.job(receipt.id).active { break }
                try await Task.sleep(for: .seconds(1))
            }
            let history = try await again.jobs(thread: thread.thread)
            XCTAssertEqual(history.count, 1)
            XCTAssertEqual(history.first?.state, "completed")
            XCTAssertTrue(history.first?.result?.trimmingCharacters(in: .whitespacesAndNewlines) == "IOS_RETURN")
            let retry = Submission(thread: thread.thread, prompt: "Never executed", ref: nil, mode: .custom, automatic: [])
            let hold = try await again.submit(retry)
            XCTAssertEqual(hold.state, "waiting")
            let stopped = try await again.update(hold.id, approve: false)
            XCTAssertEqual(stopped.state, "cancelled")
        } catch {
            try? await fleet.unpair(device)
            throw error
        }
        try await fleet.unpair(device)
    }
}
