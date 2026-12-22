import XCTest
@testable import Workspace

final class DesktopTests: XCTestCase {
    func testOneShotDurationAndConfirmation() {
        let allowed = DesktopRequest(prompt: "Review",reason: .visualCheck,seconds:30,confirmed:true)
        XCTAssertTrue(allowed.valid)
        for seconds in [3,120] {
            XCTAssertFalse(DesktopRequest(prompt:"Review",reason:.canvas,seconds:seconds,confirmed:true).valid)
        }
        XCTAssertFalse(DesktopRequest(prompt:"Review",reason:.canvas,seconds:60,confirmed:false).valid)
        XCTAssertFalse(DesktopRequest(prompt:"   ",reason:.canvas,seconds:60,confirmed:true).valid)
    }

    func testNoUnverifiedExitIsReportedAsComplete() {
        XCTAssertTrue(DesktopEvent.uncertain.requiresCheck)
        let unknown = DesktopEvent(phase:.ended,issue:nil,closed:nil,sent:true,forced:nil)
        XCTAssertTrue(unknown.requiresCheck)
        XCTAssertTrue(unknown.summary.contains("麦克风"))
        let result = DesktopEvent(phase:.ended,issue:"cancelled",closed:true,sent:true,forced:false)
        XCTAssertFalse(result.requiresCheck)
        XCTAssertTrue(result.summary.contains("已核实退出"))
        XCTAssertFalse(DesktopEvent.message("arbitrary text").contains("arbitrary text"))
    }

    func testInviteCannotRequestDesktopWithoutScreen() throws {
        let invite = Invitation(version:1,endpoint:"https://127.0.0.1:17473",pin:String(repeating:"b",count:64),
                                code:String(repeating:"m",count:43),name:"Mac",grants:["skydive"])
        let obj: [String:Any] = ["version":1,"endpoint":invite.endpoint,"pin":invite.pin,
                                 "code":invite.code,"name":invite.name,"grants":invite.grants!]
        let raw = String(decoding: try JSONSerialization.data(withJSONObject:obj), as:UTF8.self)
        XCTAssertThrowsError(try Invitation.parse(raw))
    }

    @MainActor func testPendingExitSurvivesLossOfAccessAndDoesNotCrossPairings() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let node = Device(id: UUID().uuidString, name: "Mac", role: "primary", platform: "Darwin",
                          client: UUID().uuidString, address: NodeAddress(endpoint: "https://127.0.0.1:17473",
                            pin:String(repeating:"c",count:64)), grants: ["screen"])
        let key = DesktopConnection.key(for: node)
        let id = UUID().uuidString.lowercased()
        defaults.set(id, forKey: key)
        let control = DesktopConnection(defaults: defaults)
        await control.reconcile(node)
        XCTAssertEqual(control.result?.requiresCheck, true)
        XCTAssertFalse(control.running)
        XCTAssertEqual(defaults.string(forKey: key), id)
        let other = Device(id:node.id,name:node.name,role:node.role,platform:node.platform,
                           client:UUID().uuidString,address:node.address,grants:node.grants)
        let fresh = DesktopConnection(defaults: defaults)
        await fresh.reconcile(other)
        XCTAssertNil(fresh.result)
        fresh.clear()
        XCTAssertEqual(defaults.string(forKey: key), id)
        control.clear()
        XCTAssertNil(defaults.string(forKey: key))
    }

    #if targetEnvironment(simulator)
    @MainActor func testDesktopFixture() async throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Workspace Desktop QA" else {
            throw XCTSkip("Requires a disposable Mac UI stub and synthetic screen")
        }
        let fleet = Fleet()
        if fleet.devices.isEmpty {
            let invite = try disposableInvite("WorkspaceDesktopUI.json")
            guard invite.name == "Workspace Desktop QA", try invite.address.checkedURL().host == "127.0.0.1",
                  Set(invite.grants ?? []) == ["skydive","screen"] else { throw NodeError.invite }
            try await fleet.pair(invite)
        }
        guard fleet.devices.count == 1, let peer = fleet.devices.first,
              peer.name == "Workspace Desktop QA", try peer.address.checkedURL().host == "127.0.0.1",
              Set(peer.grants) == ["skydive","screen"] else { throw NodeError.identity }
        let node = try Node(peer)
        let report: DesktopReport = try await node.get("skydive")
        XCTAssertEqual(report.status,"ready")
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName:suite))
        defer { defaults.removePersistentDomain(forName:suite) }
        let control = DesktopConnection(defaults:defaults)
        let command = DesktopRequest(prompt:"hold this sample", reason:.visualCheck,seconds:15,confirmed:true)
        control.start(command,device:peer)
        try await waitFor { !control.running }
        XCTAssertEqual(control.result?.issue,"screenRequired")
        let access = try await node.screens()
        let display = try XCTUnwrap(access.displays.first)
        let stream = ScreenFeed()
        let viewing = Task { await stream.watch(display,device:peer,profile:.balanced) }
        defer { stream.stop(); viewing.cancel(); control.disconnect() }
        try await waitFor { stream.frame != nil }
        control.start(command,device:peer)
        try await waitFor { control.phase == .working }
        try await Task.sleep(for:.seconds(6.6))
        XCTAssertEqual(control.phase,.working)
        control.stop(takeover:true)
        try await waitFor { !control.running }
        XCTAssertEqual(control.result?.issue,"takeover")
        XCTAssertEqual(control.result?.closed,true)
        let key = DesktopConnection.key(for:peer)
        XCTAssertNil(defaults.string(forKey:key))
        let lost = DesktopRequest(prompt:"hold before reconnect",reason:.canvas,seconds:15,confirmed:true)
        control.start(lost,device:peer)
        try await waitFor { control.phase == .working }
        control.disconnect()
        XCTAssertEqual(control.result?.requiresCheck, true)
        XCTAssertEqual(defaults.string(forKey:key),lost.id)
        let relaunched = DesktopConnection(defaults:defaults)
        relaunched.start(DesktopRequest(prompt:"never sent",reason:.canvas,seconds:15,confirmed:true),device:peer)
        XCTAssertFalse(relaunched.running)
        await relaunched.reconcile(peer)
        XCTAssertEqual(relaunched.result?.closed, true)
        XCTAssertEqual(relaunched.result?.issue, "connectionLost")
        XCTAssertNil(defaults.string(forKey:key))
        let reportAfterResume: DesktopReport = try await node.get("skydive")
        XCTAssertEqual(reportAfterResume.history.first?.id,lost.id)
        let second = DesktopRequest(prompt:"hold again",reason:.canvas,seconds:15,confirmed:true)
        control.start(second, device:peer)
        try await waitFor { control.phase == .working }
        stream.stop()
        try await waitFor { !control.running }
        XCTAssertTrue(control.result?.closed == true)
        let final: DesktopReport = try await node.get("skydive")
        XCTAssertTrue(final.history.first?.closed == true)
        XCTAssertEqual(final.history.first?.id,second.id)
    }

    @MainActor private func waitFor(_ check: () -> Bool) async throws {
        for _ in 0..<100 {
            if check() { return }
            try await Task.sleep(for:.milliseconds(60))
        }
        XCTFail("Expected state did not arrive")
        throw NodeError.reply
    }
    #endif
}
