import XCTest
@testable import Workspace

final class ReplyTests: XCTestCase {
    func testExportRestoresOnlyTheCompleteAnswerAndPreservesUTF8() throws {
        let body = String(repeating: "测", count: 127) + "👩‍💻\r\n    **原文**\n\u{0}尾行"
        let prompt = String(repeating: "秘密问题", count: 45)
        func sample(_ result: String?, input: String = "", id: String = "job",
                    state: String = "completed", updated: Double = 2) -> WorkItem {
            WorkItem(id: id, thread: "thread", prompt: input.isEmpty ? prompt : input, action: "resume",
                     mode: "assisted", state: state, ref: "ref", project: "private", result: result,
                     error: nil, created: 1, updated: updated, started: 1, tokens: 42)
        }
        let short = sample(String(body.unicodeScalars.prefix(128)), input: String(prompt.unicodeScalars.prefix(128)))
        let full = sample(body)
        for chosen in [short, full] {
            let document = try ReplyDocument(full: full, selected: chosen)
            XCTAssertEqual(document.bytes, Data(body.utf8))
        }
        for other in [sample("bad"), sample(body, input: "bad"), sample(nil), sample(body, id: "other"),
                      sample(body, state: "running"), sample(body, updated: 3)] {
            XCTAssertThrowsError(try ReplyDocument(full: other, selected: short))
        }
        XCTAssertThrowsError(try ReplyDocument(full: full, selected: sample(String(body.prefix(48)))))
        XCTAssertThrowsError(try ReplyDocument(full: full, selected: sample(body, state: "failed")))
        let zone = try XCTUnwrap(TimeZone(secondsFromGMT: 28800))
        XCTAssertEqual(ReplyDocument.filename(at: 0, format: .text, timeZone: zone), "Workspace-19700101-080000.txt")
        XCTAssertEqual(ReplyDocument.filename(at: 0, format: .markdown, timeZone: zone), "Workspace-19700101-080000.md")
    }

    func testStoredIdentityMatchesTheDesktopLabelsWithoutDisplayingTheCredential() {
        let first = "123456789abc", last = "9876543210ab"
        let address = NodeAddress(endpoint: "https://127.0.0.1:17443",
                                  pin: first + String(repeating: "f", count: 40) + last)
        let device = Device(id: "computer", name: "Studio", role: "primary", platform: "Darwin",
                            client: String(repeating: "d", count: 18) + "659abc", address: address, grants: [])
        XCTAssertEqual(device.address.displayedFingerprint, first + "…" + last)
        XCTAssertEqual(device.pairedPhoneSuffix, "659abc")
        XCTAssertNotEqual(address.pin, address.displayedFingerprint)
    }

    @MainActor func testConnectionFailureReasonsPreserveReadRecovery() {
        let stopped = NodeError.connection(.cannotConnectToHost)
        let slow = NodeError.connection(.timedOut)
        XCTAssertTrue(stopped.localizedDescription.contains("原服务"))
        XCTAssertTrue(slow.localizedDescription.contains("超时"))
        XCTAssertTrue(ReadRecovery.retryable(stopped))
        XCTAssertTrue(ReadRecovery.retryable(slow))
        XCTAssertTrue(ReadRecovery.retryable(NodeError.connection(.notConnectedToInternet)))
        for code in [URLError.Code.serverCertificateUntrusted, .serverCertificateNotYetValid,
                     .serverCertificateHasUnknownRoot, .secureConnectionFailed, .userCancelledAuthentication] {
            XCTAssertFalse(ReadRecovery.retryable(NodeError.connection(code)))
        }
    }

    @MainActor func testConversationReadRecoveryAndDelayLimit() async throws {
        var delays = [Int]()
        var notice = [Bool]()
        var reads = 0
        let value = try await ReadRecovery.recover(
            current: { true }, reconnecting: { notice.append($0) }, pause: { delays.append($0) }
        ) {
            reads += 1
            if reads == 1 { throw NodeError.offline }
            if reads < 8 { throw NodeError.response(503, "busy") }
            return "final"
        }
        XCTAssertEqual(value, "final")
        XCTAssertEqual(reads, 8)
        XCTAssertEqual(delays, [1, 2, 4, 8, 15, 15, 15])
        XCTAssertEqual(notice, [true, false])
    }

    @MainActor func testConversationReadStopsOnAccessAndProtocolErrors() async {
        for code in [408, 502, 503, 504] {
            XCTAssertTrue(ReadRecovery.retryable(NodeError.response(code, "")))
        }
        let errors: [Error] = [NodeError.identity, NodeError.forbidden, NodeError.unauthorized,
                               NodeError.grantsChanged, NodeError.reply, CancellationError(),
                               NodeError.response(404, "task_not_found"), NodeError.response(429, "")]
        for error in errors {
            var reads = 0
            do {
                let _: Int = try await ReadRecovery.recover(
                    current: { true }, reconnecting: { _ in XCTFail("Not a reconnectable error") },
                    pause: { _ in throw CancellationError() }
                ) {
                    reads += 1
                    throw error
                }
                XCTFail("Expected the original error")
            } catch {}
            XCTAssertEqual(reads, 1)
        }
    }

    @MainActor func testOldConversationCannotRetryOrPublishLateReply() async throws {
        for duringPause in [false, true] {
            var current = true
            var reads = 0
            do {
                _ = try await ReadRecovery.recover(
                    current: { current }, reconnecting: { _ in }, pause: { _ in current = false }
                ) {
                    reads += 1
                    if duringPause { throw NodeError.offline }
                    current = false
                    return "late reply"
                }
                XCTFail("Published a reply after the conversation changed")
            } catch is CancellationError {}
            XCTAssertEqual(reads, 1)
        }
    }

    @MainActor func testCancelledConversationIgnoresInFlightResult() async throws {
        let task = Task {
            try await ReadRecovery.recover(current: { true }, reconnecting: { _ in XCTFail() }) {
                withUnsafeCurrentTask { $0?.cancel() }
                return "late reply"
            }
        }
        do {
            _ = try await task.value
            XCTFail("Published a reply after cancellation")
        } catch is CancellationError {}
    }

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
        let target = "WorkspaceReplyFilesQA.json"
        if FileManager.default.fileExists(atPath: URL.cachesDirectory.appending(path: target).path) {
            let recipient = try disposableInvite(target)
            guard recipient.name == "Workspace Reply Files QA", Set(recipient.grants ?? []) == ["files", "upload"],
                  recipient.address != invite.address else { throw NodeError.invite }
            try await fleet.pair(recipient)
            XCTAssertEqual(fleet.answerDestinations.map(\.name), [recipient.name])
            XCTAssertTrue(UserDefaults.standard.synchronize())
        }
    }
    #endif
}
