import XCTest
@testable import Workspace

final class PairTests: XCTestCase {
    private let pin = String(repeating: "a", count: 64)

    @MainActor func testSameEndpointNeverUsesInviteOrReplacesOriginalPairing() async throws {
        let name = "PairTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let address = NodeAddress(endpoint: "https://127.0.0.1:17443", pin: pin)
        let original = Device(id: "mac", name: "Studio", role: "primary", platform: "Darwin",
                              client: "first", address: address, grants: ["terminal", "sessions"])
        let other = Device(id: "new", name: "Studio", role: "primary", platform: "Darwin",
                           client: "other", address: .init(endpoint: address.endpoint,
                           pin: String(repeating: "b", count: 64)), grants: ["files"])
        let key = "workspace.pairedDevices.v1"
        let saved = try JSONEncoder().encode([original])
        defaults.set(saved, forKey: key)
        let fleet = Fleet(defaults: defaults)
        guard case .duplicate? = fleet.pairingIssue(address) else { return XCTFail() }
        XCTAssertNil(fleet.pairingIssue(.init(endpoint: "https://127.0.0.1:17444", pin: other.address.pin)))
        let data: [String: Any] = ["version": 1, "endpoint": address.endpoint, "name": "Studio",
                                   "code": String(repeating: "x", count: 43), "pin": other.address.pin]
        let invite = try Invitation.parse(String(decoding: JSONSerialization.data(withJSONObject: data), as: UTF8.self))
        do {
            try await fleet.pair(invite)
            XCTFail("Should fail before connecting")
        } catch NodeError.endpointConflict {}
        XCTAssertEqual(defaults.data(forKey: key), saved)
        defaults.set(try JSONEncoder().encode([original, other]), forKey: key)
        let legacy = Fleet(defaults: defaults)
        XCTAssertEqual(legacy.conflictingDevices(for: original).map(\.client), ["other"])
        XCTAssertEqual(legacy.conflictingDevices(for: other).map(\.client), ["first"])
        guard case .duplicate? = legacy.pairingIssue(other.address) else { return XCTFail() }
        XCTAssertEqual(legacy.devices.count, 2)
    }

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

    func testGrantPreview() throws {
        var input: [String: Any] = [
            "version": 1, "endpoint": "https://100.64.0.1:17443", "name": "Test",
            "code": String(repeating: "x", count: 43), "pin": pin
        ]
        func parse() throws -> Invitation {
            try Invitation.parse(String(decoding: JSONSerialization.data(withJSONObject: input), as: UTF8.self))
        }
        XCTAssertNil(try parse().grants)
        input["grants"] = ["resume"]
        XCTAssertThrowsError(try parse())
        input["grants"] = ["sessions", "resume"]
        XCTAssertEqual(try parse().grants, ["sessions", "resume"])
        input["grants"] = ["replies"]
        XCTAssertThrowsError(try parse())
        input["grants"] = ["sessions", "replies"]
        XCTAssertEqual(try parse().grants, ["sessions", "replies"])
        input["grants"] = ["terminal", "sessions"]
        XCTAssertEqual(try parse().grants, ["terminal", "sessions"])
        input["grants"] = ["unknown"]
        XCTAssertThrowsError(try parse())
        input["grants"] = ["terminal", "terminal"]
        XCTAssertThrowsError(try parse())
    }

    func testCurrentThreadDependsOnItsOwnAction() {
        let chat = Conversation(deviceID: "local")
        let work = Conversation(deviceID: "local", ref: "example")
        XCTAssertTrue(chat.canRead(with: ["chat"]))
        XCTAssertFalse(chat.canRead(with: ["sessions", "resume"]))
        XCTAssertTrue(work.canRead(with: ["sessions", "resume"]))
        for partial in [["chat"], ["sessions", "replies"], ["resume"], ["files"]] {
            XCTAssertFalse(work.canRead(with: partial))
        }
    }

    func testReplyConsentAndResponseBinding() throws {
        var device = Device(id: "Mac", name: "Test", role: "primary", platform: "macOS", client: "test",
                            address: NodeAddress(endpoint: "https://127.0.0.1:17443", pin: pin), grants: [])
        for grants in [["sessions"], ["sessions","resume"], ["replies"]] {
            device.grants = grants
            XCTAssertFalse(SessionReplies.allowed(on: device))
        }
        device.grants = ["sessions","replies"]
        XCTAssertTrue(SessionReplies.allowed(on: device))
        let ref = String(repeating: "a", count: 32)
        let session = AgentSession(ref: ref, tool: "OMP", project: "QA", state: "busy", updated: 0, resumable: false)
        let good = SessionReplies(ref: ref, project: "QA", tool: "OMP",
                                  messages: [String(repeating: "好", count: 3000), "OK", "早"], hidden: true)
        XCTAssertEqual(try good.checked(for: session), good)
        for (id, project, tool) in [(String(repeating: "b", count: 32), "QA", "OMP"),
                                    (ref, "Other", "OMP"), (ref, "QA", "Codex CLI")] {
            let changed = SessionReplies(ref: id, project: project, tool: tool, messages: ["ok"], hidden: false)
            XCTAssertThrowsError(try changed.checked(for: session))
        }
        for texts in [[""], ["a\0b"], ["1","2","3","4"], [String(repeating: "好", count: 3001)]] {
            let invalid = SessionReplies(ref: ref, project: "QA", tool: "OMP", messages: texts, hidden: false)
            XCTAssertThrowsError(try invalid.checked(for: session))
        }
    }

    func testTransportReuseAndPinIsolation() throws {
        let address = NodeAddress(endpoint: "https://100.64.0.1:17443", pin: pin)
        let other = NodeAddress(endpoint: address.endpoint, pin: String(repeating: "b", count: 64))
        defer { Node.forgetConnections(to: address); Node.forgetConnections(to: other) }
        let owner = try Node(address, token: "first")
        let another = try Node(address, token: "second")
        XCTAssertTrue(owner.session === another.session)
        XCTAssertTrue(try Node(other, token: "first").session !== owner.session)
        XCTAssertTrue(try Node(address).session !== owner.session)
        XCTAssertNil(owner.session.configuration.httpCookieStorage)
        XCTAssertNil(owner.session.configuration.urlCredentialStorage)
        XCTAssertEqual(owner.request("status").value(forHTTPHeaderField: "Authorization"), "Bearer first")
        XCTAssertEqual(another.request("status").value(forHTTPHeaderField: "Authorization"), "Bearer second")
        Node.forgetConnections(to: address)
        XCTAssertTrue(try Node(address, token: "first").session !== owner.session)
    }

    #if targetEnvironment(simulator)
    @MainActor
    func testDesktopPermissionChangesWithoutRepairing() async throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Workspace Access QA" else {
            throw XCTSkip("Dedicated desktop pairing simulator required")
        }
        let invite = try disposableInvite("WorkspaceAccessQA.json")
        guard invite.name == "Workspace Access QA", invite.grants == ["files"] else { throw NodeError.invite }
        let suite = "test." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fleet = Fleet(defaults: defaults)
        try await fleet.pair(invite)
        let first = try XCTUnwrap(fleet.devices.first)
        let node = try Node(first)
        defer { try? first.credential.remove() }
        XCTAssertEqual(fleet.online[first.id]?.projects, [])

        // The local test harness alone edits the grant. No admin route exists on the node.
        func step(_ name: String) async throws {
            let signal = URL.cachesDirectory.appending(path: "WorkspaceAccessQA-" + name)
            try Data().write(to: signal, options: .withoutOverwriting)
            defer { try? FileManager.default.removeItem(at: signal) }
            for _ in 0..<150 {
                if !FileManager.default.fileExists(atPath: signal.path) { return }
                try await Task.sleep(for: .milliseconds(100))
            }
            XCTFail("Desktop fixture timeout at " + name)
            throw NodeError.offline
        }

        try await step("project")
        await fleet.refresh()
        XCTAssertEqual(fleet.online[first.id]?.projects, [])
        XCTAssertTrue(fleet.sessions.isEmpty)
        try await step("read")
        await fleet.refresh()
        let read = try XCTUnwrap(fleet.sessions.first)
        XCTAssertEqual(read.device.client, first.client)
        XCTAssertEqual(read.session.project, "Example")
        XCTAssertFalse(read.session.resumable)
        let replies = try await node.recentReplies(for: read.session)
        XCTAssertEqual(replies.messages, ["Fixture ready"])

        try await step("preview")
        await fleet.refresh()
        XCTAssertEqual(fleet.online[first.id]?.projects, ["Example"])
        XCTAssertEqual(fleet.sessions.map(\.session.ref), [read.session.ref])
        try await step("add")
        await fleet.refresh()
        XCTAssertEqual(fleet.online[first.id]?.projects, ["Example", "移动端"])
        XCTAssertEqual(fleet.sessions.count, 2)
        XCTAssertTrue(fleet.sessions.allSatisfy { !$0.session.resumable && $0.device.client == first.client })
        let second = try XCTUnwrap(fleet.sessions.first { $0.session.project == "移动端" })
        XCTAssertNotEqual(second.session.ref, read.session.ref)

        try await step("resume")
        await fleet.refresh()
        let restored = Fleet(defaults: defaults)
        XCTAssertEqual(restored.devices.first?.client, first.client)
        XCTAssertEqual(restored.devices.first?.address, first.address)
        XCTAssertEqual(restored.devices.first?.grants, ["files", "resume", "sessions"])
        await restored.refresh()
        let current = try XCTUnwrap(restored.sessions.first { $0.session.project == "移动端" })
        XCTAssertTrue(current.session.resumable)
        XCTAssertFalse(SessionReplies.allowed(on: current.device))
        XCTAssertEqual(current.session.ref, second.session.ref)
        do {
            _ = try await node.recentReplies(for: read.session)
            XCTFail("Stale session was allowed to read replies")
        } catch NodeError.forbidden {}
        let request = Submission(thread: UUID().uuidString.lowercased(), prompt: "继续 OMP",
                                 ref: current.session.ref, mode: .assisted, automatic: [], project: "移动端")
        let waiting = try await node.submit(request)
        XCTAssertEqual(waiting.state, "waiting")
        var result = try await node.control(.approve, for: waiting)
        for _ in 0..<100 {
            if ["completed", "failed", "cancelled"].contains(result.state) { break }
            try await Task.sleep(for: .milliseconds(100))
            result = try await node.job(waiting.id)
        }
        XCTAssertEqual(result.state, "completed")
        XCTAssertEqual(result.result, "plain")
        await restored.refresh()
        XCTAssertEqual(restored.history[first.id]?.first?.id, waiting.id)
        restored.open(try XCTUnwrap(restored.jobs.first))
        XCTAssertEqual(restored.conversation.thread, waiting.thread)
        try await step("hold")
        let oldRead = Task { await restored.refresh(current.device) }
        try await step("readonly")
        try await restored.verifyConnection(to: current.device)
        XCTAssertEqual(restored.online[first.id]?.grants, ["files", "sessions"])
        XCTAssertNil(restored.conversation.deviceID)
        try await step("release")
        await oldRead.value
        XCTAssertEqual(restored.online[first.id]?.grants, ["files", "sessions"])
        XCTAssertEqual(Fleet(defaults: defaults).devices.first?.grants, ["files", "sessions"])
        XCTAssertTrue(restored.jobs.isEmpty)
        await restored.refresh()
        XCTAssertTrue(restored.sessions.allSatisfy { !$0.canResume })
        // Normal discovery has a four-second cache. A targeted handoff always rescans the roots.
        try await restored.refreshForHandoff([XCTUnwrap(restored.devices.first)])
        XCTAssertEqual(restored.sessions.map(\.session.ref), [read.session.ref])
        XCTAssertFalse(try XCTUnwrap(restored.sessions.first).canResume)
        try await step("holdError")
        let lateFailure = Task { await restored.refresh(current.device) }
        try await step("withdraw")
        // A notification can verify status before the next regular poll.
        try await restored.verifyConnection(to: current.device)
        try await step("releaseError")
        await lateFailure.value
        XCTAssertNil(restored.errors[first.id])
        XCTAssertEqual(restored.online[first.id]?.grants, ["files"])
        XCTAssertFalse(restored.canPollReviews(current.device))
        XCTAssertEqual(Fleet(defaults: defaults).devices.first?.grants, ["files"])
        XCTAssertEqual(restored.online[first.id]?.projects, [])
        XCTAssertTrue(restored.sessions.isEmpty)
        XCTAssertTrue(restored.jobs.isEmpty)
        XCTAssertNil(restored.conversation.deviceID)
        XCTAssertNotEqual(Fleet(defaults: defaults).conversation.thread, waiting.thread)
        await restored.refresh()
        XCTAssertTrue(restored.sessions.isEmpty)
        XCTAssertTrue(restored.jobs.isEmpty)
        let jobs = try await node.jobs(thread: waiting.thread)
        XCTAssertTrue(jobs.isEmpty)
        do {
            _ = try await node.job(waiting.id)
            XCTFail("Withdrawn access returned the old task result")
        } catch NodeError.forbidden {}
        do {
            _ = try await node.submit(request)
            XCTFail("Replaying a request after withdrawal returned the old result")
        } catch NodeError.forbidden {}
        do {
            let _: SessionCatalog = try await node.get("sessions")
            XCTFail("Stale device was allowed to discover sessions")
        } catch NodeError.forbidden {}
        let final = try XCTUnwrap(Fleet(defaults: defaults).devices.first)
        XCTAssertEqual(final.grants, ["files"])
        XCTAssertEqual(final.client, first.client)
        try await restored.unpair(final)
        XCTAssertTrue(restored.devices.isEmpty)
        try await step("done")
    }

    @MainActor
    func testDeclinesChangedPermissions() async throws {
        let invite = try disposableInvite("WorkspaceGrantsTest.json")
        guard invite.grants == ["sessions"] else { throw NodeError.invite }
        let changed = Invitation(version: invite.version, endpoint: invite.endpoint, pin: invite.pin,
                                 code: invite.code, name: invite.name, grants: [])
        do {
            let (device, token, _) = try await Node.enroll(changed, name: "mismatch-test")
            try await Node(device.address, token: token).delete("pair")
            XCTFail("An unconfirmed grant was accepted")
        } catch NodeError.grantsChanged {}
    }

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
