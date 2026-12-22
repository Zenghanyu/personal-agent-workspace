import XCTest
@testable import Workspace

final class SessionSelectionTests: XCTestCase {
    private func device(_ name: String, _ id: String, writing: Bool = true) -> Device {
        Device(id: id, name: name, role: "primary", platform: "Darwin", client: id + "-client",
               address: NodeAddress(endpoint: "https://127.0.0.1:17443", pin: String(repeating: "1", count: 64)),
               grants: writing ? ["sessions", "resume"] : ["sessions"])
    }
    private func item(_ d: Device, _ project: String, _ id: String, state: String = "idle") -> LocatedSession {
        LocatedSession(device: d, session: AgentSession(ref: String(repeating: id, count: 32), tool: "OMP",
                       project: project, state: state, updated: 123,
                       resumable: state == "idle" && d.grants.contains("resume")))
    }
    private var mac: Device { device("Mac", "m") }
    private var mini: Device { device("Mac Mini", "n") }
    private var vps: Device { device("VPS-2", "v", writing: false) }
    private var rows: [LocatedSession] {
        [item(mac, "web", "a"), item(mac, "web-api", "b"), item(mini, "web-api", "c"),
         item(mini, "天气", "d"), item(vps, "财务", "e")]
    }
    private func select(_ prompt: String, online: Set<String> = ["m","n","v"]) -> SessionSelection {
        SessionSelection(prompt, devices: [mac,mini,vps], sessions: rows, online: online,
                         projects: ["m":["web", "web-api"], "n":["web-api", "天气", "empty"]])
    }

    func testCasualChatDoesNotRequestRouting() {
        for prompt in ["继续 解释", "请继续聊天", "继续回答", "继续说吧", "Open the project", "resumeLater"] {
            XCTAssertFalse(SessionSelection.isContinuation(prompt), prompt)
        }
        for prompt in ["继续刚才的工作", "请帮我在Mac上继续web-api", "Continue OMP QA", "接续天气", "resume web"] {
            XCTAssertTrue(SessionSelection.isContinuation(prompt), prompt)
        }
    }

    func testOverlappingAndBilingualNames() {
        XCTAssertEqual(select("继续Mac的web-api").choices.map(\.id), [rows[1].id])
        XCTAssertEqual(select("接续Mac Mini上的天气项目").choices.map(\.id), [rows[3].id])
        XCTAssertEqual(select("Continue mac WEB").choices.map(\.id), [rows[0].id])
        let target = select("在 mac mini 上继续 WEB-API")
        XCTAssertEqual(target.prompt, "继续 WEB-API")
        XCTAssertEqual(target.choices.map(\.id), [rows[2].id])
        XCTAssertEqual(select("请帮我在Mac上继续web-api").choices.map(\.id), [rows[1].id])
        XCTAssertEqual(select("继续刚才的工作").choices.map(\.id), rows.map(\.id))
        XCTAssertEqual(select("继续 empty").choices.count, 0)
        XCTAssertTrue(SessionSelection.mentions(in: "machine webkit sample-web ok", names: ["web","mac"]).isEmpty)
    }

    func testNoRedirectToOnlineNamesakeOrNewest() {
        for (value, cause) in [("继续 web-api", "ambiguous_device"),
                               ("继续 Mac 和 Mac Mini 的 web-api", "ambiguous_device"),
                               ("继续 web-api 和 web", "ambiguous_project"),
                               ("接续 VPS-2 财务", "read_only"),
                               ("在Mac Pro上继续web", "device_missing")] {
            XCTAssertEqual(select(value).issue, cause, value)
            XCTAssertTrue(select(value).choices.isEmpty)
        }
        let offline = select("继续 Mac Mini web-api", online: ["m"])
        XCTAssertEqual(offline.issue, "device_missing")
        XCTAssertTrue(offline.choices.isEmpty)
        XCTAssertEqual(select("继续 web-api", online: ["m"]).issue, "ambiguous_device")
        XCTAssertEqual(select("继续 天气", online: ["m"]).issue, "device_missing")
        let duplicate = SessionSelection("继续 Mac", devices: [mac, device("Mac", "m2")],
                                         sessions: rows, online: ["m","m2"], projects: [:])
        XCTAssertEqual(duplicate.issue, "ambiguous_device")
    }

    func testPinnedSessionDoesNotSilentlyAbsorbAnotherTarget() {
        func pinned(_ text: String) -> SessionSelection {
            SessionSelection(text, devices: [mac, mini], sessions: rows, online: ["m","n"],
                             projects: [:], pinned: rows[1])
        }
        XCTAssertEqual(pinned("继续 Mac Mini web-api").issue, "session_conflict")
        XCTAssertEqual(pinned("继续 web").issue, "session_conflict")
        XCTAssertNil(pinned("继续 web-api").issue)
    }

    func testRecheckBeforeSending() throws {
        let scope = select("继续 Mac web-api")
        let ref = rows[1].id
        XCTAssertEqual(try scope.target(for: ref, current: rows, online: ["m","n"]).device.client, mac.client)
        for change in [[item(mini, "web-api", "b")], [item(mac, "web", "b")],
                       [item(mac, "web-api", "b", state: "busy")], rows + [rows[1]], []] {
            XCTAssertThrowsError(try scope.target(for: ref, current: change, online: ["m","n"]))
        }
        XCTAssertThrowsError(try scope.target(for: rows[2].id, current: rows, online: ["m","n"]))
        XCTAssertThrowsError(try scope.target(for: ref, current: rows, online: ["n"]))
    }

    func testScopeBeforeLimitAndMinimalPayload() throws {
        let other = Array(repeating: rows[2], count: 420)
        let scope = SessionSelection("继续 Mac web", devices: [mac,mini], sessions: other + rows,
                                     online: ["m","n"], projects: [:])
        XCTAssertEqual(scope.choices.map(\.id), [rows[0].id])
        let body = Routing(prompt: scope.prompt, sessions: scope.choices.map(\.session))
        let wire = String(decoding: try JSONEncoder().encode(body), as: UTF8.self)
        for value in [mini.name, mac.client, mini.client, rows[2].id, "web-api", mac.address.pin] {
            XCTAssertFalse(wire.contains(value))
        }
    }
}
