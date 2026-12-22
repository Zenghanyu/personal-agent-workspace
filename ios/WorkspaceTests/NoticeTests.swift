import XCTest
import UserNotifications
@testable import Workspace

final class NoticeTests: XCTestCase {
    private let client = String(repeating: "d", count: 24)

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
