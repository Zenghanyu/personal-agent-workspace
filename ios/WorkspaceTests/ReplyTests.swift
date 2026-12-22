import XCTest
@testable import Workspace

final class ReplyTests: XCTestCase {
    func testAssistantName() {
        XCTAssertEqual(AssistantIdentity.original, "Link")
        XCTAssertEqual(AssistantIdentity.validName("  小林 ✨  "), "小林 ✨")
        for invalid in [" ", "\u{200b}", "A\nB", "a\u{202e}b", String(repeating: "字", count: 17)] {
            XCTAssertNil(AssistantIdentity.validName(invalid))
        }
    }

    func testRegenerationPinsOriginalConversationAndGatesComputerActions() throws {
        var thread = Conversation(deviceID: "demo")
        let item = WorkItem(id: UUID().uuidString, thread: thread.thread, prompt: "继续",
                            action: "chat", mode: "autonomous", state: "completed", ref: nil, project: nil,
                            result: "回答", error: nil, created: 1, updated: 4, started: 2, tokens: 20)
        let next = try XCTUnwrap(item.regenerate(in: thread, mode: .custom, automaticChat: false))
        XCTAssertNotEqual(next.id, item.id)
        XCTAssertEqual(next.thread, item.thread)
        XCTAssertEqual(next.intent, "chat")
        XCTAssertEqual(next.prompt, item.prompt)
        XCTAssertTrue(next.automatic.isEmpty)
        XCTAssertNil(item.regenerate(in: Conversation(deviceID: "demo"), mode: .autonomous, automaticChat: true))
        thread.ref = String(repeating: "b", count: 32)
        XCTAssertNil(item.regenerate(in: thread, mode: .autonomous, automaticChat: true))
        let task = WorkItem(id: "agent", thread: thread.thread, prompt: "保存文件",
                            action: "resume", mode: "autonomous", state: "completed", ref: thread.ref, project: "demo",
                            result: "ok", error: nil, created: 1, updated: 4, started: 2, tokens: 30)
        let repeatTask = try XCTUnwrap(task.regenerate(in: thread, mode: .autonomous, automaticChat: true))
        XCTAssertEqual(repeatTask.mode, .assisted)
        XCTAssertEqual(repeatTask.ref, task.ref)
        XCTAssertEqual(repeatTask.project, "demo")
        XCTAssertTrue(repeatTask.automatic.isEmpty)
    }

    func testTimelineWorksWithOlderNodes() throws {
        var job: [String: Any] = ["id": "job", "thread": "sample", "prompt": "hello", "action": "chat",
                                  "mode": "assisted", "state": "waiting", "created": 1, "updated": 1]
        func kinds() throws -> [String] {
            let item = try JSONDecoder().decode(WorkItem.self, from: JSONSerialization.data(withJSONObject: job))
            return item.timeline(on: "home").map(\.kind)
        }
        XCTAssertEqual(try kinds(), ["submitted", "waiting"])
        job["started"] = 2
        job["updated"] = 4
        job["state"] = "completed"
        XCTAssertEqual(try kinds(), ["submitted", "chat"])
        job["steps"] = [["timestamp": 3, "kind": "approach", "detail": "Compare the two routes."]]
        XCTAssertEqual(try kinds(), ["submitted", "chat", "approach"])
    }

    #if targetEnvironment(simulator)
    @MainActor
    func testPrepareIsolatedReplyFixture() async throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Workspace Reply QA" else {
            throw XCTSkip("Only prepare the dedicated reply simulator")
        }
        let invite = try disposableInvite("WorkspaceReplyQA.json")
        let fleet = Fleet()
        guard fleet.devices.isEmpty, invite.name == "Workspace Reply QA", invite.grants == ["chat"]
        else { throw NodeError.invite }
        try await fleet.pair(invite)
        XCTAssertEqual(fleet.host?.name, invite.name)
    }
    #endif
}
