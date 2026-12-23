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

#if targetEnvironment(simulator)
@MainActor
func waitForSimulatorPairings(_ fleet: Fleet, mode: Autonomy? = nil) async throws {
    if let mode {
        XCTAssertNotNil(fleet.host)
        UserDefaults.standard.set(mode.rawValue, forKey: "mode")
    }
    XCTAssertTrue(UserDefaults.standard.synchronize())
    XCTAssertEqual(Fleet().devices, fleet.devices)
    // XCTest can terminate the host immediately. Wait for the simulator's
    // preferences daemon to finish writing before the UI test relaunch.
    let file = URL.libraryDirectory.appending(path: "Preferences/app.personalagent.workspace.plist")
    var persistedCount: Int?
    for _ in 0..<100 {
        if let data = try? Data(contentsOf: file),
           let saved = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           let pairs = saved["workspace.pairedDevices.v1"] as? Data,
           let devices = try? JSONDecoder().decode([Device].self, from: pairs) {
            persistedCount = devices.count
            if devices == fleet.devices,
               mode == nil || saved["mode"] as? String == mode?.rawValue,
               fleet.host == nil || saved["workspace.assistantHost.v1"] != nil { return }
        }
        try await Task.sleep(for: .milliseconds(125))
    }
    XCTFail("Expected \(fleet.devices.count) pairings, read \(persistedCount ?? 0) from simulator preferences")
}
#endif

final class HostTests: XCTestCase {
    #if targetEnvironment(simulator)
    @MainActor func testPrepareHostChoice() async throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Workspace Host Choice QA"
        else { throw XCTSkip("Use the dedicated dual-host simulator") }
        let fleet = Fleet()
        guard fleet.devices.isEmpty else { throw NodeError.duplicate }
        for name in ["Alpha", "Beta"] {
            let invite = try disposableInvite("WorkspaceHost" + name + ".json")
            guard invite.name == name, invite.grants == ["chat"] else { throw NodeError.invite }
            try await fleet.pair(invite)
        }
        XCTAssertEqual(fleet.host?.name, "Alpha")
        XCTAssertEqual(fleet.chatHosts.map(\.name), ["Alpha", "Beta"])
        UserDefaults.standard.set(AssistantIdentity.original, forKey: AssistantIdentity.key)
        try await waitForSimulatorPairings(fleet, mode: .autonomous)
    }
    #endif

    private func server(_ id: String, client: String? = nil, grants: [String] = ["chat"],
                        role: String = "host") -> Device {
        Device(id: id, name: id, role: role, platform: "Linux", client: client ?? "pair-" + id,
               address: NodeAddress(endpoint: "https://127.0.0.1:" + (id == "Alpha" ? "17471" : "17472"),
                                    pin: String(repeating: id == "Alpha" ? "a" : "b", count: 64)),
               grants: grants)
    }

    @MainActor func testChatNeverChangesServersWhenOpeningAnOldThread() async throws {
        let suite = "test." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = server("Alpha"), second = server("Beta")
        let previous = Conversation(deviceID: second.id)
        defaults.set(try JSONEncoder().encode([first, second]), forKey: "workspace.pairedDevices.v1")
        let fleet = Fleet(defaults: defaults)
        XCTAssertEqual(fleet.host, first)
        guard case let .send(target, thread, nil) = try await fleet.route("补充上一条", from: previous)
        else { return XCTFail("Missing original chat") }
        XCTAssertEqual(target.id, second.id)
        XCTAssertEqual(thread, previous)
        let revoked = server("Beta", grants: ["sessions"])
        defaults.set(try JSONEncoder().encode([first, revoked]), forKey: "workspace.pairedDevices.v1")
        do {
            _ = try await Fleet(defaults: defaults).route("补充上一条", from: previous)
            XCTFail("Revoked conversation must not be forwarded")
        } catch let error as WorkFailure { XCTAssertEqual(error.code, "read_only") }
    }

    @MainActor func testDefaultIsBoundToThePairingAndNeverFallsBack() async throws {
        let suite = "host." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func restore(_ devices: [Device]) throws -> Fleet {
            defaults.set(try JSONEncoder().encode(devices), forKey: "workspace.pairedDevices.v1")
            return Fleet(defaults: defaults)
        }
        let first = server("Alpha"), second = server("Beta")
        let local = server("Studio", role: "primary")
        let initial = try restore([local, first, second])
        XCTAssertEqual(initial.chatHosts, [first, second])
        XCTAssertEqual(initial.host, first)
        XCTAssertEqual(try restore([second, first]).host, first)
        do {
            try await initial.chooseHost(local)
            XCTFail("A primary device cannot be assigned as a host")
        } catch NodeError.forbidden {}
        let changed = Device(id: first.id, name: first.name, role: "host", platform: "Linux",
                             client: first.client, address: second.address, grants: ["chat"])
        for replacement in [server("Alpha", client: "new"), server("Alpha", grants: []), changed, local] {
            let fleet = try restore([second, replacement])
            XCTAssertNil(fleet.host)
            do {
                _ = try await fleet.route("新对话", from: Conversation())
                XCTFail("Missing host must not fall back")
            } catch let error as WorkFailure { XCTAssertEqual(error.code, "host_selection") }
        }
        let fleet = try restore([first, second])
        let old = fleet.conversation
        fleet.openNotice(RequestRoute(client: second.client, kind: .plan, id: UUID().uuidString.lowercased()))
        XCTAssertEqual(fleet.planBrowserHost, second)
        XCTAssertEqual(fleet.host, first)
        XCTAssertEqual(fleet.conversation, old)
        guard case let .send(device, thread, nil) = try await fleet.route("新的消息", from: old) else {
            return XCTFail("A new chat should use the preferred OpenClaw host")
        }
        XCTAssertEqual(device, first)
        XCTAssertEqual(thread.deviceID, first.id)
    }

    func testHostAliasDoesNotExpandToUnrelatedServers() {
        let first = server("Alpha"), second = server("Beta")
        let targets = [first, second]
        func resolve(_ text: String) -> [Device] {
            SessionSelection.destinations(in: text, devices: targets, defaultHost: second.client)
        }
        XCTAssertEqual(resolve("在智能体主机上继续"), [second])
        XCTAssertEqual(resolve("在 Alpha 上继续"), [first])
        XCTAssertEqual(resolve("继续 Alpha 和智能体主机的工作"), targets)
        XCTAssertEqual(resolve("在副设备上继续"), targets)
    }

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
            guard case let .send(_, thread, nil) = try await fleet.route(text, from: Conversation())
            else { return XCTFail("A normal chat must not offer a deferred session") }
            fleet.conversation = thread
            XCTAssertEqual(thread.deviceID, device.id)
            let input = Submission(thread: thread.thread, prompt: text, ref: nil, mode: .assisted, automatic: [])
            let receipt = try await Node(device).submit(input)
            XCTAssertEqual(receipt.state, "waiting")
            _ = try await Node(device).control(.approve, for: receipt)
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
            let stopped = try await again.control(.cancel, for: hold)
            XCTAssertEqual(stopped.state, "cancelled")
        } catch {
            try? await fleet.unpair(device)
            throw error
        }
        try await fleet.unpair(device)
    }
}
