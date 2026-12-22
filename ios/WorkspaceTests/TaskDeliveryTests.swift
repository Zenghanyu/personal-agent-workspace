import XCTest
@testable import Workspace

final class TaskDeliveryTests: XCTestCase {
    private let thread = UUID().uuidString.lowercased()
    private let ref = String(repeating: "a", count: 32)

    private func data(_ item: Submission) throws -> [String:Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(item)) as? [String:Any])
    }

    func testRequestOmissionAndMatching() throws {
        var next = Submission(thread: thread, prompt: "继续 OMP", ref: ref, mode: .autonomous, automatic: [])
        XCTAssertNil(try data(next)["collect"])
        next.collect = true
        XCTAssertEqual(try data(next)["collect"] as? Bool, true)
        let chat = Submission(thread: thread, prompt: "Hello", ref: nil, mode: .autonomous, automatic: [], collect: true)
        XCTAssertNil(try data(chat)["collect"])
        let job = WorkItem(id: next.id, thread: thread, prompt: "继续 OMP", action: "resume", mode: "autonomous",
                           state: "completed", ref: ref, project: "QA", result: "ok", error: nil,
                           created: 1, updated: 2, started: 1, tokens: 5, output: "ready")
        let retry = try XCTUnwrap(job.regenerate(in: Conversation(thread: thread, deviceID: "mac", ref: ref),
                                                mode: .autonomous, automaticChat: true))
        XCTAssertNotEqual(retry.id, next.id)
        XCTAssertEqual(retry.mode, .assisted)
        XCTAssertTrue(retry.collect)
        let good = Delivery(id: String(repeating: "f", count: 64), name: "报告.txt", sha256: String(repeating: "b", count: 64),
                            size: 7, modified: 2, job: job.id, project: "QA", tool: "OMP", published: 4)
        try good.validate()
        XCTAssertEqual(good.origin, "QA · OMP")
        var changed = good
        changed.project = "Other"
        var older = good
        older.job = UUID().uuidString.lowercased()
        let list = DeliveryCatalog(files: [older, good, changed], checked: Date())
        XCTAssertEqual(list.outputs(of: job), [good])
        changed.tool = nil
        XCTAssertThrowsError(try changed.validate())
        changed = good
        changed.job = "../private"
        XCTAssertThrowsError(try changed.validate())
        changed = good
        changed.published = .nan
        XCTAssertThrowsError(try changed.validate())
    }

    #if targetEnvironment(simulator)
    @MainActor func testPrepareOutputs() async throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Workspace Output QA" else {
            throw XCTSkip("Only prepare a dedicated simulator")
        }
        let fleet = Fleet()
        if fleet.devices.isEmpty {
            let invite = try disposableInvite("WorkspaceOutputUI.json")
            guard invite.name == "Workspace Output QA", try invite.address.checkedURL().host == "127.0.0.1",
                  Set(invite.grants ?? []) == ["files","sessions","resume"] else { throw NodeError.invite }
            try await fleet.pair(invite)
        } else {
            guard fleet.devices.count == 1, fleet.devices.first?.name == "Workspace Output QA",
                  try fleet.devices.first?.address.checkedURL().host == "127.0.0.1" else { throw NodeError.identity }
            await fleet.refresh()
        }
        XCTAssertTrue(fleet.supportsTaskFiles(on: try XCTUnwrap(fleet.devices.first)))
        XCTAssertEqual(fleet.sessions.count, 1)
        guard case let .send(device, conversation, _) = try await fleet.route("Continue OMP QA", from: Conversation())
        else { return XCTFail("An idle file-producing session must route immediately") }
        XCTAssertEqual(device.client, fleet.sessions.first?.device.client)
        XCTAssertEqual(conversation.ref, fleet.sessions.first?.session.ref)
        XCTAssertNotNil(conversation.ref)
    }
    #endif
}
