import XCTest
@testable import Workspace

final class ReviewTests: XCTestCase {
    func testNotificationRoutesAreBoundToOneClientAndRequest() {
        let client = String(repeating: "a", count: 24)
        let id = UUID().uuidString.lowercased()
        let route = RequestRoute(client: client, kind: .review, id: id)
        XCTAssertEqual(RequestRoute(key: route.key), route)
        XCTAssertEqual(route.userInfo, ["workspace": "workspace.\(client).review.\(id)"])
        XCTAssertNotEqual(route, RequestRoute(client: client, kind: .job, id: id))
        XCTAssertNotEqual(route, RequestRoute(client: String(repeating: "b", count: 24), kind: .review, id: id))
        for invalid in ["", route.key + ".allow", "workspace.\(client).allow.\(id)",
                        "workspace.\(client).review.not-a-uuid", "workspace.pad.job.\(id)",
                        "workspace.\(String(repeating: "z", count: 24)).job.\(id)"] {
            XCTAssertNil(RequestRoute(key: invalid))
        }
    }

    private func example() -> AgentReview {
        let first = AgentReview.Question(id: "0", header: "平台", text: "需要哪些系统？",
            choices: [.init(label: "iOS", description: ""), .init(label: "Mac", description: "")],
            multiple: true, allowText: true)
        let second = AgentReview.Question(id: "1", header: "版本", text: "版本号？", choices: [],
                                          multiple: false, allowText: true)
        return AgentReview(id: UUID().uuidString, tool: "Claude Code", project: "sample",
                           kind: "question", title: "提问", detail: "", state: "pending", ref: nil,
                           job: nil, decision: nil, created: 1, updated: 1, expires: 500,
                           questions: [first, second])
    }

    func testOnlyExactUnambiguousReviewCanBeOpened() throws {
        let first = example()
        let second = example()
        XCTAssertEqual(try AgentReview.match([first, second], id: second.id), second)
        XCTAssertThrowsError(try AgentReview.match([first], id: second.id))
        XCTAssertThrowsError(try AgentReview.match([second, second], id: second.id))
        XCTAssertFalse(first.canRead(["sessions", "resume"]))
        XCTAssertTrue(first.canRead(["review"]))
        XCTAssertNil(first.receipt)
    }

    func testReceiptStatesDoNotReportSuccessfulExecutionOrReuseQuestionText() throws {
        for (state, decision, text) in [("sent", "allow", "等待电脑端读取"), ("received", "allow", "已读取单次批准"),
                                        ("received", "answer", "已读取回答"), ("received", "deny", "已读取拒绝"),
                                        ("expired", "allow", "已过期"), ("cancelled", "allow", "已取消")] {
            let item = AgentReview(id: "123", tool: "OMP", project: "QA", kind: "permission",
                                   title: "private", detail: "private", state: state, ref: nil, job: "task",
                                   decision: decision, created: 1, updated: 2, expires: 3, questions: [])
            XCTAssertFalse(item.canRead(["review", "resume"]))
            XCTAssertTrue(item.canRead(["sessions", "resume"]))
            let receipt = try XCTUnwrap(item.receipt)
            XCTAssertTrue(receipt.contains(text))
            XCTAssertFalse(receipt.contains("private"))
            XCTAssertFalse(receipt.contains("执行成功"))
        }
    }

    func testMultiSelectAndTypedAnswersStaySeparate() throws {
        let item = example()
        let options = item.questions[0]
        var draft = ReviewDraft()
        XCTAssertNil(draft.answer(item))
        draft.choose("iOS", for: options)
        draft.choose("Mac", for: options)
        XCTAssertNil(draft.answer(item))
        draft.write(" 4 ", for: item.questions[1])
        XCTAssertEqual(draft.answer(item)?.answers, ["0": ["iOS", "Mac"], "1": ["4"]])
        draft.write("Windows", for: options)
        XCTAssertEqual(draft.answer(item)?.answers["0"], ["Windows"])
        draft.choose("iOS", for: options)
        XCTAssertEqual(draft.answer(item)?.answers["0"], ["iOS"])
        draft.choose("iOS", for: options)
        XCTAssertNil(draft.answer(item))
        draft.choose("Unexpected", for: options)
        XCTAssertNil(draft.answer(item))
    }

    #if targetEnvironment(simulator)
    func testLoopbackHookReplies() async throws {
        let input = URL.cachesDirectory.appending(path: "WorkspaceReviewTest.json")
        guard FileManager.default.fileExists(atPath: input.path) else {
            throw XCTSkip("Start the review fixture on a disposable loopback node.")
        }
        let bytes = try Data(contentsOf: input)
        try FileManager.default.removeItem(at: input)
        let invite = try Invitation.parse(String(decoding: bytes, as: UTF8.self))
        guard try invite.address.checkedURL().host == "127.0.0.1", invite.grants == ["review"] else {
            throw NodeError.invite
        }
        let (device, token, _) = try await Node.enroll(invite, name: "review-simulator")
        let client = try Node(device.address, token: token)
        do {
            for action in ["allow", "deny", "answer"] {
                var pending: AgentReview?
                for _ in 0..<60 {
                    pending = try await client.reviews().first { $0.state == "pending" }
                    if pending != nil { break }
                    try await Task.sleep(for: .milliseconds(200))
                }
                let item = try XCTUnwrap(pending)
                XCTAssertFalse(item.project.isEmpty)
                if action == "answer" {
                    XCTAssertEqual(item.tool, "Claude Code")
                    var draft = ReviewDraft()
                    draft.choose("iOS", for: try XCTUnwrap(item.questions.first))
                    try await client.respond(to: item, with: try XCTUnwrap(draft.answer(item)))
                } else {
                    guard item.permission, item.detail == "git status", item.tool == "Codex CLI" else {
                        throw NodeError.reply
                    }
                    try await client.respond(to: item, with: ReviewReply(action: action))
                }
                do {
                    try await client.respond(to: item, with: ReviewReply(action: "allow"))
                    XCTFail("Replayed a closed request")
                } catch NodeError.response(409, _) {}
            }
            var receipts: [AgentReview] = []
            for _ in 0..<30 {
                receipts = try await client.reviews().filter { $0.state == "received" }
                if receipts.count == 3 { break }
                try await Task.sleep(for: .milliseconds(200))
            }
            XCTAssertEqual(receipts.count, 3)
            XCTAssertTrue(receipts.allSatisfy { $0.detail.isEmpty && $0.questions.isEmpty })
        } catch {
            try? await client.delete("pair")
            throw error
        }
        try await client.delete("pair")
    }
    #endif
}
