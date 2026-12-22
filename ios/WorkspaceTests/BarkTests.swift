import XCTest
@testable import Workspace

final class BarkTests: XCTestCase {
    @MainActor func testPlanNoticeOnlyReopensTheOriginalHost() throws {
        let client = String(repeating: "a", count: 24)
        let id = UUID().uuidString.lowercased()
        let route = RequestRoute(client: client, kind: .plan, id: id)
        let target = "paw-workspace://plan/\(id)/" + BarkLink.marker(route)
        XCTAssertEqual(BarkLink(try XCTUnwrap(URL(string: target)), clients: [client]), .request(route))
        for text in [target + "?retry=true", target + "#cancel", target.replacingOccurrences(of: "plan", with: "job")] {
            XCTAssertNil(BarkLink(try XCTUnwrap(URL(string: text)), clients: [client]))
        }
        let other = String(repeating: "c", count: 24)
        XCTAssertNil(BarkLink(try XCTUnwrap(URL(string: target)), clients: [other]))
        let suite = "test." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func fleet(_ role: String, _ pairing: String, _ grants: [String]) throws -> Fleet {
            let host = Device(id: "host", name: "Host", role: role, platform: "Linux", client: pairing,
                              address: NodeAddress(endpoint: "https://127.0.0.1:17471",
                                                   pin: String(repeating: "b", count: 64)), grants: grants)
            defaults.set(try JSONEncoder().encode([host]), forKey: "workspace.pairedDevices.v1")
            return Fleet(defaults: defaults)
        }
        for wrong in try [fleet("host", other, ["chat"]), fleet("primary", client, ["chat"]),
                         fleet("host", client, ["sessions"])] {
            wrong.openNotice(route)
            XCTAssertNil(wrong.planReceipt)
            XCTAssertNil(wrong.request)
            XCTAssertEqual(wrong.receipt?.symbol, "exclamationmark.triangle.fill")
        }
        let current = try fleet("host", client, ["chat"])
        let origin = current.conversation
        current.openNotice(route)
        XCTAssertEqual(current.planReceipt?.id, id)
        XCTAssertTrue(current.planReceipt?.fromNotice == true)
        XCTAssertEqual(current.activityTab, 3)
        XCTAssertEqual(current.selection, 3)
        XCTAssertEqual(current.conversation, origin)
        XCTAssertNil(current.request)
        current.openNotice(RequestRoute(client: client, kind: .delivery, id: String(repeating: "d", count: 64)))
        XCTAssertNil(current.openedDelivery)
        XCTAssertEqual(current.receipt, .unavailable("当前配对没有文件读取权限"))
        let job = RequestRoute(client: client, kind: .job, id: id)
        current.request = job
        current.finish(job, message: "已确认执行")
        XCTAssertEqual(current.receipt?.symbol, "checkmark.circle.fill")
    }

    func testPlanModesRemainIndependentAndOptional() throws {
        let old = Data(#"{"active":true,"paused":false,"resultMode":"all"}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(BarkStatus.self, from: old).plans)
        let new = Data(#"{"active":true,"paused":false,"resultMode":"off","planMode":"important"}"#.utf8)
        let status = try JSONDecoder().decode(BarkStatus.self, from: new)
        XCTAssertEqual(status.results, .off)
        XCTAssertEqual(status.plans, .important)
        for phase in ["attention", "expired"] {
            XCTAssertTrue(BarkPlans.important.includes(phase))
            XCTAssertFalse(BarkPlans.off.includes(phase))
        }
        XCTAssertTrue(BarkPlans.all.includes("completed"))
        XCTAssertFalse(BarkPlans.important.includes("completed"))
        for phase in ["waiting", "running", "cancelled", "paused", "draft", "linking"] {
            XCTAssertFalse(BarkPlans.all.includes(phase))
        }
    }

    func testResultRoutesUseExactPairingAndNeverAllowActions() throws {
        let client = String(repeating: "a", count: 24)
        let id = UUID().uuidString.lowercased()
        let route = RequestRoute(client: client, kind: .result, id: id)
        let target = "paw-workspace://result/\(id)/" + BarkLink.marker(route)
        XCTAssertEqual(BarkLink(try XCTUnwrap(URL(string: target)), clients: [client]), .request(route))
        for value in [target + "?approve=true", target.replacingOccurrences(of: "result", with: "job"),
                      target.replacingOccurrences(of: "result", with: "review")] {
            XCTAssertNil(BarkLink(try XCTUnwrap(URL(string: value)), clients: [client]))
        }
        XCTAssertNil(BarkLink(try XCTUnwrap(URL(string: target)), clients: [String(repeating: "b", count: 24)]))
        func item(_ state: String, _ output: String? = nil) -> WorkItem {
            WorkItem(id: id, thread: id, prompt: "private", action: "resume", mode: "autonomous",
                     state: state, ref: nil, project: "project", result: "private", error: nil,
                     created: 1, updated: 8, started: 2, tokens: nil, output: output)
        }
        XCTAssertFalse(BarkResults.off.includes(item("failed")))
        XCTAssertFalse(BarkResults.important.includes(item("completed")))
        XCTAssertTrue(BarkResults.important.includes(item("completed", "ready")))
        XCTAssertTrue(BarkResults.important.includes(item("interrupted")))
        XCTAssertTrue(BarkResults.all.includes(item("completed")))
        XCTAssertFalse(BarkResults.all.includes(item("cancelled")))
        XCTAssertFalse(BarkResults.all.includes(item("waiting")))
        XCTAssertFalse(BarkResults.all.includes(item("running", "ready")))
        let before = Data(#"{"active":true,"paused":false}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(BarkStatus.self, from: before).results)
    }

    func testBarkGETExampleAndMissingNotificationPermission() {
        let key = "Device_Key-123456"
        let url = "https://api.day.app/\(key)/title/body?group=example&ttl=600"
        for example in ["curl -X GET '\(url)'", "curl \"\(url)\"", "curl \(url)", "curl -X GET \(url)"] {
            XCTAssertEqual(BarkKey.parse(example), key)
            let disabled = example.replacingOccurrences(of: key, with: "YOUR_KEY")
            XCTAssertNil(BarkKey.parse(disabled))
            XCTAssertTrue(BarkKey.placeholder(disabled))
        }
        for input in ["YOUR_KEY", "your_key", "Your_Device_Key", "https://api.day.app/your_key/example",
                      "curl -X POST '\(url)'", "curl -X GET '\(url)' extra", "curl '\(url)' '\(url)'",
                      "curl '\(url)'\\", "curl -X GET '\(url)\n'", "curl -X GET 'http://api.day.app/\(key)'",
                      "curl -X GET 'https://api.day.app.fake/\(key)'"] {
            XCTAssertNil(BarkKey.parse(input))
        }
    }

    func testExtractOnlyOfficialDeviceKey() {
        let key = "Sample-Private_Key123456"
        for value in [key, " https://api.day.app/\(key)/这里改为推送内容  \n",
                      "https://api.day.app/\(key)?sound=default", "https://api.day.app/\(key)/one/two"] {
            XCTAssertEqual(BarkKey.parse(value), key)
        }
        for value in ["", "sample", "http://api.day.app/\(key)", "https://api.day.app.other/\(key)",
                      "https://api.day.app@other/\(key)", "https://api.day.app//\(key)",
                      "https://127.0.0.1/\(key)", "https://api.day.app:8000/\(key)", "\(key)\nother",
                      "https://api.day.app/a12345%2F7", String(repeating: "a",count: 129)] {
            XCTAssertNil(BarkKey.parse(value))
        }
    }

    func testOnlyOneExactDeviceAndRequestRoute() throws {
        let client = String(repeating: "1", count: 24)
        let other = String(repeating: "2", count: 24)
        let id = "f726ae87-bbe6-4b13-9ae5-b2231de10738"
        let marker = "13a43bacf7b2544e808d171a73f516cd3c85bed91cf9d24fa0ad07d6174e3a7c"
        let expected = RequestRoute(client: client, kind: .review, id: id)
        let literal = "paw-workspace://review/\(id)/\(marker)"
        let valid = try XCTUnwrap(URL(string: literal))
        XCTAssertEqual(BarkLink.marker(expected), marker)
        XCTAssertEqual(BarkLink(valid, clients: [other, client]), .request(expected))
        XCTAssertNil(BarkLink(valid, clients: [other]))
        for value in [literal + "?allow=1", literal + "#answer", literal + "/",
                      literal.replacingOccurrences(of: "review", with: "job"),
                      literal.replacingOccurrences(of: "review", with: "allow"),
                      literal.replacingOccurrences(of: "review", with: "me@review"),
                      literal.replacingOccurrences(of: "paw-workspace", with: "https")] {
            XCTAssertNil(BarkLink(try XCTUnwrap(URL(string: value)), clients: [client]))
        }
    }

    func testVerificationDoesNotPersistProofOrKey() throws {
        let ticket = String(repeating: "d",count: 24)
        let url = try XCTUnwrap(URL(string: "paw-workspace://verify/\(ticket)/001234"))
        XCTAssertEqual(BarkLink(url,clients: []), .verify(ticket:ticket,code:"001234"))
        XCTAssertNil(BarkLink(try XCTUnwrap(URL(string:"paw-workspace://verify/\(ticket)/1234")),clients:[]))
        let data = try JSONEncoder().encode(BarkTicket(ticket:ticket,expires:Date().timeIntervalSince1970+300))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with:data) as? [String:Any])
        XCTAssertEqual(Set(object.keys), ["ticket","expires"])
    }
}
