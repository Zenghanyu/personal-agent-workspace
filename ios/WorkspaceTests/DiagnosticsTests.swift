import XCTest
@testable import Workspace

final class DiagnosticsTests: XCTestCase {
    private let device = DeviceStatus(id: "private", name: "Building Alpha", role: "host", platform:"Darwin",
        version:1, grants:["monitor"], timestamp:10, cpu:25.4, memory:80, disk:49.9,
        uptime:200, freeBytes:123, projects:["Confidential"])

    func testSummaryDoesNotInterpolateNamesOrExternalText() throws {
        let process = ObservedProcess(pid: 87, name: "Sensitive", state:"running", memory: 100, cpu:99.4)
        let entry = ObservedService(id: String(repeating:"a", count:24), label:"Restricted", kind:"service",state:"failed")
        let report = MonitorReport(timestamp:1,total:13,cores:7,processes:[process],sources:[entry])
        try report.validate()
        let note = report.summary(device)
        for name in ["Building","Alpha","Confidential","Darwin","Sensitive","Restricted","87","private","99.4"] {
            XCTAssertFalse(note.contains(name))
        }
        XCTAssertTrue(note.contains("异常 1 个"))
        XCTAssertTrue(note.contains("CPU 25%"))
        XCTAssertTrue(note.contains("7 核"))
    }

    func testInvalidIdsAndDuplicateProcessesAreRejected() throws {
        let bad = ObservedService(id:"../other",label:"invalid",kind:"log",state:"unknown")
        let process = ObservedProcess(pid:111, name:"Name",state:"running",memory:23,cpu:331)
        XCTAssertThrowsError(try MonitorReport(timestamp:1,total:1,cores:4,processes:[process],sources:[bad]).validate())
        XCTAssertThrowsError(try MonitorReport(timestamp:2,total:2,cores:2,processes:[process,process],sources:[]).validate())
    }

    #if targetEnvironment(simulator)
    @MainActor func testPrepareMonitorUI() async throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Workspace Tools QA" else {
            throw XCTSkip("Dedicated loopback simulator required")
        }
        let fleet = Fleet()
        if fleet.devices.isEmpty {
            let invite = try disposableInvite("WorkspaceMonitorQA.json")
            guard invite.name == "Workspace Monitor QA", try invite.address.checkedURL().host == "127.0.0.1",
                  Set(invite.grants ?? []) == ["chat","monitor"] else { throw NodeError.invite }
            try await fleet.pair(invite)
        } else {
            guard fleet.devices.count == 1, fleet.host?.name=="Workspace Monitor QA",
                  try fleet.host?.address.checkedURL().host == "127.0.0.1" else { throw NodeError.identity }
            await fleet.refresh()
        }
        let host = try XCTUnwrap(fleet.host)
        XCTAssertNotNil(fleet.monitorStatus(host))
        let client = try Node(host)
        let report = try await client.diagnostics()
        let entry = try XCTUnwrap(report.sources.first { $0.log })
        let snapshot = try await client.logTail(entry)
        XCTAssertEqual(snapshot.lines, ["internal sample", "[已隐藏敏感内容]"])
    }
    #endif
}
