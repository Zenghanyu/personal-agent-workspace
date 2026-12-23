import XCTest
import UserNotifications
@testable import Workspace

final class NoticeTests: XCTestCase {
    private let client = String(repeating: "d", count: 24)

    #if targetEnvironment(simulator)
    @MainActor func testPrepareIndependentPolls() async throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Workspace Poll QA" else {
            throw XCTSkip("Only for the disposable two-node review test")
        }
        let fleet = Fleet()
        guard fleet.devices.isEmpty else { throw NodeError.duplicate }
        for label in ["Slow", "Fast"] {
            let invite = try disposableInvite("WorkspacePoll\(label).json")
            guard invite.name == "Poll \(label) QA", invite.grants == ["review"],
                  try invite.address.checkedURL().host == "127.0.0.1" else { throw NodeError.invite }
            try await fleet.pair(invite)
        }
        XCTAssertEqual(fleet.online.count, 2)
        // This test host exits immediately. The separate UI runner must see both pairings on launch.
        try await waitForSimulatorPairings(fleet)
    }
    #endif

    private func job(_ state: String, prompt: String = "continue", thread: String = "original",
                     error: String? = nil, updated: Double = 2) -> WorkItem {
        WorkItem(id: "job", thread: thread, prompt: prompt, action: "resume", mode: "assisted", state: state,
                 ref: "session", project: "work", result: nil, error: error, created: 1, updated: updated,
                 started: nil, tokens: nil)
    }

    func testApprovalAndStopAreSeparateDecisions() {
        let pending = job("waiting")
        XCTAssertTrue(JobControl.approve.permits(pending))
        XCTAssertTrue(JobControl.decline.permits(pending))
        XCTAssertFalse(JobControl.cancel.permits(pending))
        XCTAssertTrue(JobControl.cancel.permits(pending, legacyStop: true))
        for state in ["queued", "running", "failed", "cancelled", "completed", "interrupted", "unknown"] {
            XCTAssertFalse(JobControl.approve.permits(job(state)))
            XCTAssertFalse(JobControl.decline.permits(job(state)))
            XCTAssertEqual(JobControl.cancel.permits(job(state)), ["queued", "running"].contains(state))
        }
    }

    func testOnlyReportTheActualDecisionResult() {
        XCTAssertEqual(JobControl.approve.receipt(for: job("queued")), "任务已排队")
        XCTAssertEqual(JobControl.approve.receipt(for: job("running")), "任务执行中")
        XCTAssertEqual(JobControl.approve.receipt(for: job("completed")), "任务已完成")
        XCTAssertEqual(JobControl.decline.receipt(for: job("cancelled")), "任务已取消")
        for state in ["waiting", "failed", "cancelled", "interrupted", "unknown"] {
            XCTAssertNil(JobControl.approve.receipt(for: job(state)))
        }
        XCTAssertNil(JobControl.decline.receipt(for: job("cancelled", error: "withdrawn_before_start")))
        XCTAssertNil(JobControl.decline.receipt(for: job("running")))
        XCTAssertNil(JobControl.cancel.receipt(for: job("completed")))
    }

    func testLateReceiptsCannotReplaceAnotherThreadOrRestoreControls() {
        let original = job("waiting")
        XCTAssertTrue(job("queued").matches(original))
        XCTAssertFalse(job("queued", thread: "another").matches(original))
        XCTAssertFalse(job("completed", prompt: "other work").matches(original))
        var collecting = original
        collecting.output = "requested"
        XCTAssertFalse(original.matches(collecting))
        XCTAssertTrue(original.readable(with: ["sessions", "resume"]))
        XCTAssertFalse(original.readable(with: ["resume"]))
        XCTAssertFalse(original.readable(with: ["sessions", "chat"]))
        XCTAssertFalse(original.canFollow(job("queued")))
        XCTAssertFalse(job("queued").canFollow(job("running")))
        XCTAssertFalse(job("running").canFollow(job("running", updated: 5)))
        for state in ["completed", "cancelled", "failed", "interrupted"] {
            XCTAssertFalse(job("queued").canFollow(job(state)))
            XCTAssertFalse(original.canFollow(job(state)))
            XCTAssertTrue(job(state).canFollow(original))
        }
    }

    private func sample(_ kind: RequestRoute.Kind = .review) -> RequestRoute {
        RequestRoute(client: client, kind: kind, id: UUID().uuidString)
    }

    private func snapshot(_ requests: [WorkspaceNotice] = [], _ jobs: [NoticeSnapshot.Job] = [],
                          known: Bool = true) -> NoticeSnapshot {
        NoticeSnapshot(clients: [client], checkedReviews: known ? [client] : [], checkedJobs: known ? [client] : [],
                       requests: requests, offline: [], jobs: jobs)
    }

    func testNoCommandAnswerOrNameInDefaultNotification() throws {
        let route = sample()
        let notice = WorkspaceNotice(RequestSummary(id: route, device: "MacQA", project: "ProjectQA",
           agent: "AgentQA", caption: "PrivateQA", question: true, expires: 500))
        let request = notice.notification(showSource: false)
        XCTAssertNil(request.trigger)
        XCTAssertEqual(request.content.title, "助手有问题想问你")
        XCTAssertEqual(request.content.body, "打开助手查看并处理")
        XCTAssertEqual(request.content.categoryIdentifier, "")
        XCTAssertEqual(request.content.userInfo as? [String: String], ["workspace": route.key])
        let named = notice.notification(showSource: true)
        XCTAssertTrue(named.content.body.contains("MacQA · ProjectQA · AgentQA"))
        XCTAssertFalse(named.content.body.contains("PrivateQA"))
        XCTAssertNil(notice.reminderDelay(now: 505))
        XCTAssertNil(notice.reminderDelay(now: 475))
        let delay = try XCTUnwrap(notice.reminderDelay(now: 430))
        XCTAssertEqual(delay, 35)
        let later = notice.notification(showSource: false, delay: delay)
        XCTAssertNotEqual(request.identifier, later.identifier)
        XCTAssertEqual((later.trigger as? UNTimeIntervalNotificationTrigger)?.repeats, false)
    }

    func testNoRepeatsAfterReconnectOrRestart() throws {
        let notice = WorkspaceNotice(route: sample(), title: "授权", source: "不应落盘")
        let active = snapshot([notice])
        var ledger = NoticeLedger()
        XCTAssertEqual(ledger.reconcile(active, includeResults: true, includeOffline: false), [notice])
        ledger.mark(notice.route)
        ledger.mark(notice.route, reminder: true)
        let data = try JSONEncoder().encode(ledger)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(notice.source))
        ledger = try JSONDecoder().decode(NoticeLedger.self, from: data)
        XCTAssertEqual(ledger.reconcile(active, includeResults: true, includeOffline: false), [])
        XCTAssertFalse(snapshot(known: false).hasEnded(notice.route))
        XCTAssertTrue(snapshot().hasEnded(notice.route))
        XCTAssertFalse(active.hasEnded(notice.route))
        let removed = NoticeSnapshot(clients: [], checkedReviews: [], checkedJobs: [], requests: [], offline: [], jobs: [])
        XCTAssertTrue(removed.hasEnded(notice.route))
        XCTAssertTrue(ledger.reconcile(removed, includeResults: true, includeOffline: true).isEmpty)
        XCTAssertTrue(ledger.announced.isEmpty)
        XCTAssertTrue(ledger.reminders.isEmpty)
    }

    func testOnlyAnnounceObservedTransitionsAndRespectOptOut() {
        let result = WorkspaceNotice(route: sample(.result), title: "任务已结束", source: "Mac")
        let running = snapshot([], [.init(active: true, notify: false, notice: result)])
        let done = snapshot([], [.init(active: false, notify: true, notice: result)])
        var ledger = NoticeLedger()
        XCTAssertTrue(ledger.reconcile(done, includeResults: true, includeOffline: true).isEmpty)
        XCTAssertTrue(ledger.reconcile(running, includeResults: true, includeOffline: true).isEmpty)
        var muted = ledger
        XCTAssertEqual(ledger.reconcile(done, includeResults: true, includeOffline: true), [result])
        XCTAssertTrue(ledger.reconcile(done, includeResults: true, includeOffline: true).isEmpty)
        XCTAssertTrue(muted.reconcile(done, includeResults: false, includeOffline: true).isEmpty)
        XCTAssertTrue(muted.reconcile(done, includeResults: true, includeOffline: true).isEmpty)
    }

    @MainActor
    func testUnknownClientNeverOpensAnotherRequest() {
        let domain = UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        let fleet = Fleet(defaults: defaults)
        let first = sample()
        fleet.request = first
        fleet.selection = 3
        fleet.openNotice(sample())
        XCTAssertEqual(fleet.selection, 0)
        XCTAssertNil(fleet.request)
        XCTAssertEqual(fleet.receipt, .unavailable("通知对应的设备已解除配对"))
    }

    #if targetEnvironment(simulator)
    @MainActor
    func testPrepareDisposableNotificationUI() async throws {
        let url = URL.cachesDirectory.appending(path: "WorkspaceNotificationUI.json")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("Optional notification UI fixture on an empty simulator")
        }
        let invite = try Invitation.parse(String(decoding: Data(contentsOf: url), as: UTF8.self))
        try FileManager.default.removeItem(at: url)
        let fleet = Fleet()
        guard fleet.devices.isEmpty, try invite.address.checkedURL().host == "127.0.0.1",
              invite.name == "Workspace Alert QA", invite.grants == ["review"] else { throw NodeError.invite }
        try await fleet.pair(invite)
        XCTAssertEqual(fleet.devices.count, 1)
    }
    #endif
}

#if targetEnvironment(simulator)
extension NoticeTests {
    /// Replay only redacted result transitions. No notification is scheduled.
    func testWorkspaceShadowReplay() throws {
        let file = URL.cachesDirectory.appending(path: "WorkspaceShadowReplay.json")
        guard FileManager.default.fileExists(atPath: file.path) else {
            throw XCTSkip("Run experiments/workspace_shadow/replay_ios.sh on a disposable simulator")
        }
        struct Replay: Decodable {
            struct Trace: Decodable {
                let trace: [String]
                let lifecycles: [[String]]
            }
            struct Row: Decodable {
                let kind: String
                let consulted: Bool
            }
            let control: Trace
            let shadow: Trace
            let rows: [Row]
        }
        let data = try JSONDecoder().decode(Replay.self, from: Data(contentsOf: file))
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertEqual(data.shadow.trace, data.rows.map(\.kind))
        XCTAssertEqual(data.rows.filter(\.consulted).count, 16)
        XCTAssertTrue(data.rows.allSatisfy { $0.consulted == ($0.kind == "completed") })

        func replay(_ run: Replay.Trace, results: Bool) -> [String] {
            var ledger = NoticeLedger()
            var emitted: [String] = []
            var lifecycles = run.lifecycles.makeIterator()
            func consume(_ frame: NoticeSnapshot, expected: WorkspaceNotice?, kind: String) {
                let batch = ledger.reconcile(frame, includeResults: results, includeOffline: false)
                XCTAssertEqual(batch, expected.map { [$0] } ?? [])
                emitted += batch.map { _ in kind }
                batch.forEach { ledger.mark($0.route) }
                XCTAssertTrue(ledger.reconcile(frame, includeResults: results, includeOffline: false).isEmpty)
            }
            for kind in run.trace {
                switch kind {
                case "question", "permission":
                    let notice = WorkspaceNotice(RequestSummary(id: sample(), device: "Lab", project: "Docs",
                        agent: "Agent", caption: "", question: kind == "question", expires: nil))
                    consume(snapshot([notice]), expected: notice, kind: kind)
                case "completed":
                    guard let states = lifecycles.next() else { XCTFail("Missing lifecycle"); return [] }
                    XCTAssertEqual(states, ["queued", "running", "completed"])
                    let notice = WorkspaceNotice(route: sample(.result), title: "Result", source: "Lab")
                    for state in states {
                        let done = state == "completed"
                        let frame = snapshot([], [.init(active: !done, notify: done, notice: notice)])
                        consume(frame, expected: done && results ? notice : nil, kind: kind)
                    }
                case "not_granted":
                    consume(snapshot(), expected: nil, kind: kind)
                default: XCTFail("Unknown observation")
                }
            }
            XCTAssertNil(lifecycles.next())
            return emitted
        }
        for enabled in [true, false] {
            let baseline = replay(data.control, results: enabled)
            XCTAssertEqual(baseline, replay(data.shadow, results: enabled))
            XCTAssertEqual(baseline.filter { $0 == "completed" }.count, enabled ? 16 : 0)
            XCTAssertEqual(baseline.filter { $0 != "completed" }, ["question", "permission", "permission"])
        }
    }
}
#endif
