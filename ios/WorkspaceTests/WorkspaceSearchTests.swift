import XCTest
@testable import Workspace

final class WorkspaceSearchTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_800_025_200)
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 28_800)!
        return calendar
    }
    private var start: Double { calendar.startOfDay(for: now).timeIntervalSince1970 }
    private func node(_ mac: Bool) -> Device {
        Device(id: mac ? "a" : "b", name: mac ? "QA 主机" : "QA VPS", role: mac ? "primary" : "host",
               platform: mac ? "Darwin" : "Linux", client: String(repeating: mac ? "a" : "b", count: 24),
               address: NodeAddress(endpoint:"https://127.0.0.1:17468",pin:String(repeating:"b",count:64)),
               grants: ["files", "upload", "sessions", "resume", "review"], group: "Café", tags: ["客户"])
    }
    private func job(_ n: Int, action: String = "resume") -> WorkItem {
        WorkItem(id: String(n), thread: "task", prompt: "匹配项",
                 action: action, mode: "assisted", state: "failed", ref: "one", project: "QA",
                 result: "查到结果" + String(repeating: "x",count: 160) + "未索引的部分", error: "错误详情",
                 created: start - Double(n), updated: start, started: nil, tokens: nil)
    }
    private func file(_ title: String, _ mtime: Double) -> Delivery {
        Delivery(id: title, name: title, sha256: "fake", size: 1, modified: mtime)
    }
    private func source(_ mac: Bool) -> FinderSource {
        let device = node(mac)
        let request = RequestSummary(id: .init(client: device.client, kind: .review, id: UUID().uuidString),
                                    device: device.name, project: "QA", agent: "OMP", caption: "需要你授权",
                                    question: false, expires: nil, desktop: true)
        return FinderSource(device: device, online: mac, projects: ["QA", "Other"], requests: mac ? [request] : [],
                            sessions: [.init(ref:"one",tool:"OMP",project:"QA",state:"idle",updated:start,resumable:true),
                                       .init(ref:"two",tool:"Codex CLI",project:"Other",state:"busy",updated:start,resumable:false)],
                            jobs: [job(3)], deliveries: [file("昨天的任务.png",start-1), file("表格.csv",start),
                                                       file("old.png",start-9*86400)],
                            requestTimes: [request.id: start])
    }
    private func matches(_ input: String, _ scope: FinderKind? = nil, limit: Int = 120) -> [FinderRow] {
        FinderQuery(input, scope: scope, now: now, calendar: calendar).run([source(true),source(false)],limit:limit).rows
    }

    func testLocalTimeAndChinesePhrases() {
        XCTAssertEqual(matches("昨天的文件").map(\.title), ["昨天的任务.png","昨天的任务.png"])
        XCTAssertEqual(matches("今天的表格").count, 2)
        XCTAssertEqual(matches("最近7天的图片").count, 2)
        XCTAssertEqual(matches("Mac 上可接续的会话").map(\.id.item), ["one"])
        XCTAssertEqual(matches("待审批").count, 1)
        XCTAssertEqual(matches("今天等我授权的项目").first?.detail, "QA 主机 · QA · OMP")
        XCTAssertEqual(matches("忙碌的会话").count, 2)
        XCTAssertEqual(matches("离线设备").map(\.title), ["QA VPS"])
        XCTAssertEqual(matches("offline resumable sessions").count, 0)
        XCTAssertEqual(matches("失败的任务").count, 2)
    }

    func testNoSecretFieldsAndNoImplicitDisclosureOfLongReplies() {
        for phrase in ["127.0.0.1","17468","未索引的部分","错误详情",node(true).client] {
            XCTAssertTrue(matches(phrase).isEmpty, phrase)
        }
        XCTAssertEqual(matches("查到结果").count, 2)
        XCTAssertEqual(matches("CAFE 客户", .device).count, 2)
        XCTAssertEqual(matches("“昨天的任务”").count, 2)
        XCTAssertEqual(matches("files QA VPS").count, 3)
        XCTAssertEqual(matches("昨天的文件",.file,limit:1).count, 1)
    }

    func testNodeAndAliasFindTheSameSessionWithoutChangingItsIdentity() {
        var computer = node(true)
        computer.alias = "Studio"
        let sessions = source(true).sessions
        let local = FinderSource(device: computer, online: true, projects: ["QA"], requests: [],
                                 sessions: sessions, jobs: [], deliveries: [])
        let machines = [local, source(false)]
        let alias = FinderQuery("Studio", scope: .session).run(machines).rows
        let original = FinderQuery("“QA 主机”", scope: .session).run(machines).rows
        XCTAssertEqual(alias.count, sessions.count)
        XCTAssertEqual(Set(alias.map(\.id)), Set(original.map(\.id)))
        XCTAssertTrue(original.allSatisfy { $0.id.client == computer.client && $0.detail.contains("Studio") })
    }

    func testSameNameProjectsAndReferencesOnDifferentMachines() {
        let projects = matches("QA", .project).filter { $0.title == "QA" }
        XCTAssertEqual(Set(projects.map(\.id.client)).count, 2)
        let local = source(true), filter = SearchProject(client: local.device.client, name:"QA")
        let filtered = local.matching(filter,now: now.timeIntervalSince1970)
        let results = FinderQuery("").run([filtered],withinProject:true)
        XCTAssertEqual(Set(results.rows.map(\.kind)), [.request,.job,.session])
        XCTAssertEqual(results.rows.first?.kind,.request)
        XCTAssertEqual(Set(matches("OMP",.session).map(\.id)).count, 2)
    }

    func testSearchPagesAndRevocation() {
        var older = SearchHistory()
        let current = (1...40).map { job($0) }
        var device = node(true)
        let cursor = older.cursor(device,current: current)
        XCTAssertEqual(cursor,start-40)
        older.append([job(42),job(42),job(43,action:"chat")],for:device,before:start-40)
        XCTAssertEqual(older.jobs[device.client]?.map(\.id),["42"])
        XCTAssertNil(older.cursor(device,current:current))
        device.grants = []
        older.prune([device],current:[device.id:current])
        XCTAssertTrue(older.jobs[device.client]?.isEmpty ?? true)
        older.prune([],current:[:])
        XCTAssertTrue(older.jobs.isEmpty)
    }

    @MainActor func testOnlyUseLocalPairingAndCurrentGrants() throws {
        let suite = "test.search." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName:suite))
        defer { defaults.removePersistentDomain(forName:suite) }
        var locked = node(false)
        locked.grants = []
        let mac = node(true)
        defaults.set(try JSONEncoder().encode([mac,locked]),forKey:"workspace.pairedDevices.v1")
        let fleet = Fleet(defaults: defaults)
        fleet.deliveries[mac.client] = DeliveryCatalog(files:[file("local",start)],checked:now)
        fleet.deliveries[locked.client] = DeliveryCatalog(files:[file("locked",start)],checked:now)
        fleet.record(job(15),on:mac)
        fleet.record(job(16),on:locked)
        let all = fleet.searchSources(in:nil,history:.init())
        XCTAssertEqual(all.flatMap(\.deliveries).map(\.name), ["local"])
        XCTAssertEqual(all.flatMap(\.jobs).map(\.id), ["15"])
        let project = SearchProject(client:locked.client,name:"QA")
        XCTAssertEqual(fleet.searchSources(in:project,history:.init()).map(\.device.id), [locked.id])
        fleet.blockedFiles.insert(mac.client)
        XCTAssertEqual(fleet.searchSources(in:nil,history:.init()).flatMap(\.deliveries).count,0)
    }
}
