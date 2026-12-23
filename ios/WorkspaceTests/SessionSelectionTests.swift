import XCTest
@testable import Workspace

final class SessionSelectionTests: XCTestCase {
    #if targetEnvironment(simulator)
    @MainActor func testPrepareSessionActivity() async throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Workspace Activity QA"
        else { throw XCTSkip("Use the dedicated activity simulator") }
        let fleet = Fleet()
        guard fleet.devices.isEmpty else { throw NodeError.duplicate }
        let invite = try disposableInvite("WorkspaceActivity.json")
        guard invite.name == "Studio Activity", Set(invite.grants ?? []) == ["sessions", "replies"]
        else { throw NodeError.invite }
        try await fleet.pair(invite)
        let current = try XCTUnwrap(fleet.sessions.first)
        XCTAssertEqual(fleet.recentSteps(for: current), [.request, .tool])
        XCTAssertFalse(current.canResume)
        let device = current.device
        let replaced = Device(id: device.id, name: device.name, role: device.role, platform: device.platform,
                              client: "other", address: device.address, grants: device.grants)
        XCTAssertTrue(fleet.recentSteps(for: LocatedSession(device: replaced, session: current.session)).isEmpty)
        try await waitForSimulatorPairings(fleet)
    }

    @MainActor func testPrepareReplyHandoff() async throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Workspace Handoff QA" else {
            throw XCTSkip("Only prepare a dedicated simulator")
        }
        let invite = try disposableInvite("WorkspaceHandoff.json")
        let fleet = Fleet()
        let grants = Set(invite.grants ?? [])
        guard fleet.devices.isEmpty, invite.name == "Studio QA",
              grants == ["sessions", "replies", "resume"] || grants == ["sessions", "replies"]
        else { throw NodeError.invite }
        try await fleet.pair(invite)
        XCTAssertEqual(fleet.sessions.map(\.session.state), ["busy", "idle"])
        XCTAssertEqual(fleet.sessions.last?.canResume, grants.contains("resume"))
        XCTAssertNil(fleet.recentHandoff)
        UserDefaults.standard.set(AssistantIdentity.original, forKey: AssistantIdentity.key)
        UserDefaults.standard.set(Autonomy.autonomous.rawValue, forKey: "mode")
    }

    @MainActor func testPrepareTwoNodeHandoff() async throws {
        let simulator = ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"]
        let aliases = simulator == "Workspace Alias QA"
        guard simulator == "Workspace Routing QA" || aliases else {
            throw XCTSkip("Only prepare a dedicated simulator")
        }
        let studio = try disposableInvite("WorkspaceRouteStudio.json")
        let cloud = try disposableInvite("WorkspaceRouteCloud.json")
        let fleet = Fleet()
        guard fleet.devices.isEmpty, studio.name == (aliases ? "Compute" : "Studio"),
              cloud.name == (aliases ? "Compute" : "Cloud"),
              Set(studio.grants ?? []) == ["sessions", "resume"],
              Set(cloud.grants ?? []) == ["sessions", "resume", "chat"] else { throw NodeError.invite }
        try await fleet.pair(studio)
        try await fleet.pair(cloud)
        if aliases {
            XCTAssertTrue(fleet.devices.allSatisfy { $0.name == "Compute · " + $0.pairedPhoneSuffix })
            XCTAssertEqual(Set(fleet.sessions.map(\.device.name)).count, 2)
            do {
                _ = try await fleet.route("在Compute上继续", from: Conversation())
                XCTFail("A shared device name must not choose either pairing")
            } catch let error as WorkFailure { XCTAssertEqual(error.code, "ambiguous_device") }
            try await waitForSimulatorPairings(fleet, mode: .assisted)
            return
        }
        XCTAssertEqual(fleet.sessions.map(\.device.name), ["Cloud", "Studio"])
        let name = try XCTUnwrap(fleet.sessions.first?.session.project)
        XCTAssertTrue(["shared", "Cloud Codex CLI"].contains(name))
        XCTAssertTrue(fleet.sessions.allSatisfy { $0.session.project == name })
        for (prompt, reason) in [("继续「\(name)」项目", "ambiguous_device"), ("继续「缺失」项目", "project_missing")] {
            do {
                _ = try await fleet.route(prompt, from: Conversation())
                XCTFail("Unexpected destination")
            } catch let error as WorkFailure { XCTAssertEqual(error.code, reason) }
        }
        let command = "在主电脑上用 OMP 继续「\(name)」项目"
        guard case let .send(device, thread, entry?) = try await fleet.route(command, from: Conversation())
        else { return XCTFail("Expected Studio") }
        XCTAssertEqual(device.name, "Studio")
        XCTAssertEqual(thread.ref, entry.ref)
        XCTAssertEqual(entry.project, name)
        XCTAssertEqual(entry.tool, "OMP")
        XCTAssertEqual(fleet.online[device.id]?.sessionVersionCheck, true)
        do {
            _ = try await fleet.route("在副设备上继续", from: thread)
            XCTFail("Expected a pinned-session conflict")
        } catch let error as WorkFailure { XCTAssertEqual(error.code, "session_conflict") }
        try await waitForSimulatorPairings(fleet, mode: .assisted)
    }
    #endif

    private func device(_ name: String, _ id: String, writing: Bool = true, role: String = "primary") -> Device {
        Device(id: id, name: name, role: role, platform: "Darwin", client: id + "-client",
               address: NodeAddress(endpoint: "https://127.0.0.1:17443", pin: String(repeating: "1", count: 64)),
               grants: writing ? ["sessions", "resume"] : ["sessions"])
    }
    private func item(_ d: Device, _ project: String, _ id: String, state: String = "idle",
                      updated: Double = 123, tool: String = "OMP") -> LocatedSession {
        LocatedSession(device: d, session: AgentSession(ref: String(repeating: id, count: 32), tool: tool,
                       project: project, state: state, updated: updated,
                       resumable: state == "idle" && d.grants.contains("resume")))
    }
    private var mac: Device { device("Mac", "m") }
    private var mini: Device { device("Mac Mini", "n") }
    private var vps: Device { device("VPS-2", "v", writing: false) }

    func testSessionMarksNeverConfuseDevicesToolsOrProjects() throws {
        let twin = device("Mac", "m2")
        let one = item(mac, "Workspace", "a")
        let two = item(twin, "Workspace", "a")
        let other = item(mac, "Workspace", "b")
        let sample = [two, other, one]
        var marks = SessionMarks()
        marks[one] = SessionMark(pinned: true, note: "构建记录")
        XCTAssertEqual(marks.rows(sample, matching: "").map(\.device.id), ["m", "m2", "m"])
        XCTAssertEqual(marks.rows(sample, matching: "构建").map(\.device.client), [one.device.client])
        XCTAssertEqual(marks.rows(sample, matching: "BBBBBB").map(\.id), [other.id])
        XCTAssertEqual(marks[item(mac, "Workspace", "a", state: "busy", updated: 222)], marks[one])
        for changed in [two, other, item(mac, "Workspace", "a", tool: "Codex CLI"),
                        item(mac, "Other", "a")] {
            XCTAssertEqual(marks[changed], SessionMark())
        }
        let data = try JSONEncoder().encode(marks)
        let saved = String(decoding: data, as: UTF8.self)
        for value in [mac.address.endpoint, mac.address.pin, mac.client, one.id, one.session.project] {
            XCTAssertFalse(saved.contains(value))
        }
        let routing = try JSONEncoder().encode(Routing(prompt: "继续", sessions: sample.map(\.session)))
        XCTAssertFalse(String(decoding: routing, as: UTF8.self).contains("构建记录"))
        XCTAssertEqual(try JSONDecoder().decode(SessionMarks.self, from: data), marks)
        marks[one] = SessionMark()
        XCTAssertTrue(marks.isEmpty)
    }

    @MainActor func testSessionMarksRequireAccessAndArePrunedOnRevocation() throws {
        let suite = "SessionMarkTest." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let one = item(mac, "Workspace", "a"), other = item(mac, "Other", "a")
        let second = item(vps, "Workspace", "a")
        var marks = SessionMarks()
        for work in [one, other, second] { marks[work].pinned = true }
        marks.restrict(mac, to: ["Workspace"])
        XCTAssertTrue(marks[one].pinned)
        XCTAssertTrue(marks[second].pinned)
        XCTAssertFalse(marks[other].pinned)
        defaults.set(try JSONEncoder().encode(marks), forKey: SessionMarks.key)
        defaults.set(try JSONEncoder().encode([mac]), forKey: "workspace.pairedDevices.v1")
        let before = Fleet(defaults: defaults)
        XCTAssertTrue(before.sessionMarks[one].pinned)
        XCTAssertFalse(before.sessionMarks[second].pinned)
        before.updateMark(one) { $0.note = "offline" }
        XCTAssertEqual(before.sessionMarks[one].note, "")
        var revoked = mac
        revoked.grants = ["files"]
        defaults.set(try JSONEncoder().encode([revoked]), forKey: "workspace.pairedDevices.v1")
        XCTAssertTrue(Fleet(defaults: defaults).sessionMarks.isEmpty)
        XCTAssertNil(defaults.data(forKey: SessionMarks.key))
        XCTAssertEqual(SessionMark.clean("  项目 A  "), "项目 A")
        XCTAssertEqual(SessionMark.clean("  "), "")
        for raw in ["a\nb", "a\u{202E}b", String(repeating: "字", count: 25)] {
            XCTAssertNil(SessionMark.clean(raw))
        }
    }
    private var rows: [LocatedSession] {
        [item(mac, "web", "a"), item(mac, "web-api", "b"), item(mini, "web-api", "c"),
         item(mini, "天气", "d"), item(vps, "财务", "e")]
    }
    func testAliasesOnlyHandoffToAnExplicitLivePairing() throws {
        var a = device("Worker", "first")
        let b = device("worker", "second")
        a.alias = "香港节点"
        let pair = Device.labeled([a, b])
        let rows = [item(pair[0], "web", "a"), item(pair[1], "web", "a", updated: 600)]
        let live = Set(pair.map(\.id))
        func match(_ prompt: String, devices: [Device]? = nil, online: Set<String>? = nil,
                   pinned: LocatedSession? = nil) -> SessionSelection {
            SessionSelection(prompt, devices: devices ?? pair, sessions: rows, online: online ?? live,
                             projects: [:], pinned: pinned)
        }
        for text in ["在香港节点上用 OMP 继续 web 项目", #"Continue on "香港节点" OMP shared"#,
                     "Resume on “香港节点”", "在\(pair[1].name)上继续"] {
            let scope = match(text)
            XCTAssertNil(scope.issue, text)
            let target = try scope.target(for: rows[0].id, current: rows, online: live)
            XCTAssertEqual(target.device.client, text == "在\(pair[1].name)上继续" ? b.client : a.client)
            XCTAssertFalse(scope.prompt.contains("香港节点"))
        }
        XCTAssertEqual(match("在Worker上继续").issue, "ambiguous_device")
        XCTAssertEqual(match("继续香港节点").issue, "explicit_device_alias")
        XCTAssertEqual(match("在香港节点上继续", pinned: rows[1]).issue, "session_conflict")
        XCTAssertEqual(match("在香港节点上继续", online: [b.id]).issue, "device_missing")
        XCTAssertEqual(match("在香港节点上继续", devices: [b]).issue, "device_missing")
        XCTAssertEqual(match(#"Continue on "香港节点"#).issue, "device_missing")
        a.alias = nil
        XCTAssertEqual(match("在香港节点上继续", devices: [a, b]).issue, "device_missing")
        XCTAssertEqual(match(#"Continue on "香港节点" OMP"#, devices: [a, b]).issue, "device_missing")
    }

    func testDeviceNameWinsOverCommandWordsInsideIt() {
        let short = device("常", "short")
        var server = device("Node42", "long")
        for name in ["常用服务器", "常用OMP", "常接续机", "常继续机"] {
            server.alias = name
            let devices = [short, server]
            let history = [item(short, "web", "b", updated: 500), item(server, "web", "a")]
            for prompt in ["在\(name)上用 OMP 继续 web 项目", "请在\(name)上继续", "在「\(name)」上继续"] {
                let scope = SessionSelection(prompt, devices: devices, sessions: history,
                                             online: Set(devices.map(\.id)), projects: [:])
                XCTAssertNil(scope.issue, prompt)
                XCTAssertEqual(scope.choices.map(\.device.client), [server.client], prompt)
            }
            let unclear = SessionSelection("在\(name)继续", devices: devices, sessions: history,
                                           online: Set(devices.map(\.id)), projects: [:])
            XCTAssertEqual(unclear.issue, "ambiguous_device")
            XCTAssertTrue(unclear.choices.isEmpty)
        }
    }

    func testRecentStepsCannotChangeRoutingOrReplaceAStaleSession() throws {
        let busy = item(mac, "qa", "a", state: "busy", updated: 1000).session
        let idle = item(mac, "qa", "a", updated: 2000).session
        var catalog = SessionCatalog(sessions: [busy], tools: [])
        XCTAssertTrue(catalog.steps(for: busy).isEmpty)
        catalog.activity = [busy.ref: ["request", "tool", "result"]]
        XCTAssertEqual(catalog.steps(for: busy), [.request, .tool, .result])
        XCTAssertTrue(catalog.steps(for: idle).isEmpty)
        XCTAssertTrue(catalog.hasRecentWork(at: 1001))
        XCTAssertFalse(catalog.hasRecentWork(at: 2000))
        XCTAssertFalse(catalog.hasRecentWork(at: 100))
        let routing = try JSONEncoder().encode(Routing(prompt: "qa", sessions: catalog.sessions))
        XCTAssertFalse(String(decoding: routing, as: UTF8.self).contains("result"))
        for hints in [["tool", "end"], ["end", "result"], ["tool", "request"], ["tool", "arbitrary-name"],
                      ["tool", "result", "tool", "result", "tool", "result"]] {
            catalog.activity = [busy.ref: hints]
            XCTAssertTrue(catalog.steps(for: busy).isEmpty)
        }
        let ended = SessionCatalog(sessions: [idle], tools: [], activity: [idle.ref: ["tool", "failed"]])
        XCTAssertEqual(ended.steps(for: idle), [.tool, .failed])
        XCTAssertFalse(ended.hasRecentWork(at: 2001))
        let legacy = try JSONDecoder().decode(SessionCatalog.self, from: Data(#"{"sessions":[],"tools":[]}"#.utf8))
        XCTAssertNil(legacy.activity)
    }

    func testProjectSummaryPrioritizesBusyThenRecentAndOmitsOtherProjects() {
        let catalog = SessionCatalog(sessions: [
            item(mac, "api", "a", updated: 90).session, item(mac, "web", "b", updated: 100).session,
            item(mac, "api", "c", state: "busy", updated: 10).session,
            item(mac, "old", "d", updated: 5).session, item(mac, "hidden", "e", updated: 999).session
        ], tools: [])
        let names = ["empty", "web", "api", "old"]
        let visible = ProjectSummary.list(names, catalog: catalog)
        XCTAssertEqual(visible.map(\.id), ["api", "web", "old", "empty"])
        XCTAssertEqual(visible.map(\.count), [2, 1, 1, 0])
        XCTAssertEqual(visible.map(\.busy), [1, 0, 0, 0])
        XCTAssertTrue(ProjectSummary.list(names, catalog: nil).allSatisfy { $0.count == nil })
    }

    func testDeviceProjectSessionsRequireOriginalPairingAndExactProject() {
        let all = ProjectSessions(device: mac, project: nil)
        XCTAssertEqual(rows.filter(all.includes).map(\.id), [rows[0].id, rows[1].id])
        XCTAssertFalse(all.includes(item(mini, "web", "a")))
        let scope = ProjectSessions(device: mac, project: "web")
        XCTAssertEqual(rows.filter(scope.includes).map(\.id), [rows[0].id])
        XCTAssertFalse(scope.includes(item(mini, "web", "a")))
        var readOnly = mac
        readOnly.grants = ["sessions"]
        let session = item(readOnly, "web", "a")
        XCTAssertTrue(scope.includes(session))
        XCTAssertFalse(session.canResume)
        readOnly.grants = ["terminal"]
        XCTAssertFalse(scope.includes(item(readOnly, "web", "a")))
        for (client, address) in [
            ("new-owner", mac.address),
            (mac.client, NodeAddress(endpoint: mac.address.endpoint, pin: String(repeating: "2", count: 64)))
        ] {
            let changed = Device(id: mac.id, name: mac.name, role: mac.role, platform: mac.platform,
                                 client: client, address: address, grants: mac.grants)
            XCTAssertFalse(scope.includes(item(changed, "web", "a")))
        }
    }

    private func select(_ prompt: String, online: Set<String> = ["m","n","v"]) -> SessionSelection {
        SessionSelection(prompt, devices: [mac,mini,vps], sessions: rows, online: online,
                         projects: ["m":["web", "web-api"], "n":["web-api", "天气", "empty"]])
    }

    func testHandoffIsBoundToTheOriginalPairingAndSession() {
        let original = item(mac, "web", "a")
        XCTAssertTrue(original.canResume)
        XCTAssertTrue(item(mac, "web", "a", updated: 124).matchesSource(original))
        let other = Device(id: mac.id, name: mac.name, role: mac.role, platform: mac.platform,
                           client: "another", address: mac.address, grants: mac.grants)
        let moved = Device(id: mac.id, name: mac.name, role: mac.role, platform: mac.platform,
                           client: mac.client, address: NodeAddress(endpoint: mac.address.endpoint,
                           pin: String(repeating: "2", count: 64)), grants: mac.grants)
        for different in [item(mac, "web", "b"), item(mac, "api", "a"), item(mac, "web", "a", tool: "Codex CLI"),
                          item(other, "web", "a"), item(moved, "web", "a"), item(mini, "web", "a")] {
            XCTAssertFalse(different.matchesSource(original))
        }
        for grant in ["sessions", "resume"] {
            var restricted = mac
            restricted.grants.removeAll { $0 == grant }
            XCTAssertFalse(LocatedSession(device: restricted, session: original.session).canResume)
        }
        for state in ["unknown", "busy"] {
            let stale = AgentSession(ref: original.id, tool: "OMP", project: "web", state: state,
                                     updated: 124, resumable: true)
            XCTAssertFalse(LocatedSession(device: mac, session: stale).canResume)
        }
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
        XCTAssertEqual(pinned("继续 Codex CLI").issue, "session_conflict")
        XCTAssertEqual(pinned("继续 Claude Code").issue, "session_conflict")
        XCTAssertEqual(pinned("继续 OMP 和 Codex").issue, "ambiguous_tool")
        XCTAssertNil(pinned("继续 OMP").issue)
        XCTAssertNil(pinned("继续 web-api").issue)
    }

    func testOfflineLatestAndCloseAlternativesCannotFallThrough() {
        let online = item(mac, "web", "a", updated: 200)
        func scope(_ timestamp: Double, text: String = "继续刚才的工作") -> SessionSelection {
            let other = item(mini, "天气", "b", updated: timestamp)
            return SessionSelection(text, devices: [mac, mini], sessions: [online, other],
                                    online: ["m"], projects: [:])
        }
        for time in [230.0, 200, 171] {
            XCTAssertEqual(scope(time).issue, "recent_session_offline")
            XCTAssertTrue(scope(time).choices.isEmpty)
        }
        XCTAssertEqual(scope(170).choices.map(\.id), [online.id])
        XCTAssertEqual(scope(230, text: "继续 Mac 的 OMP").choices.map(\.id), [online.id])
        XCTAssertEqual(scope(230, text: "继续 web 项目").choices.map(\.id), [online.id])
        XCTAssertEqual(scope(230, text: "继续天气项目").issue, "device_missing")
    }

    func testRolesToolsAndExplicitMissingProjects() {
        let cloud = device("Cloud", "c", role: "secondary")
        let here = item(mac, "web-api", "a")
        let elsewhere = item(cloud, "web-api", "b", updated: 300)
        let cli = item(cloud, "mobile", "c", tool: "Codex CLI")
        func scope(_ text: String) -> SessionSelection {
            SessionSelection(text, devices: [mac,cloud], sessions: [elsewhere,here,cli],
                             online: ["m","c"], projects: [:])
        }
        for input in ["在主电脑上继续 web-api 项目", "请在主设备上用 OMP 继续 web-api",
                      "在 Mac 继续 web-api", "继续主电脑上的 web-api"] {
            XCTAssertTrue(SessionSelection.isContinuation(input), input)
            XCTAssertEqual(scope(input).choices.map(\.id), [here.id], input)
            XCTAssertTrue(scope(input).prompt.hasPrefix("继续"))
        }
        XCTAssertEqual(scope("在副设备上继续 web-api").choices.map(\.id), [elsewhere.id])
        XCTAssertEqual(scope("用 Codex CLI 继续 mobile").choices.map(\.id), [cli.id])
        XCTAssertEqual(scope("用 OMP 继续 web-api").issue, "ambiguous_device")
        XCTAssertEqual(scope("在主设备上继续 Cloud 的项目").issue, "ambiguous_device")
        XCTAssertEqual(select("在主设备上继续").issue, "ambiguous_device")
        for text in ["继续乙项目", "继续 web-api-old 项目", "继续「没登记」项目", "继续项目：没有",
                     "在主设备上继续消失的项目", "Continue project missing"] {
            XCTAssertEqual(scope(text).issue, "project_missing", text)
            XCTAssertTrue(scope(text).choices.isEmpty, text)
        }
        for text in ["继续这个项目", "继续刚才的项目", "继续项目里的工作", "继续刚才的工作"] {
            XCTAssertNil(scope(text).issue, text)
        }
        XCTAssertFalse(SessionSelection.isContinuation("用 OMP 继续解释这段代码"))
    }

    func testExplicitProjectCannotMatchPartOfItsNameOrAnotherMention() {
        let session = item(mac, "甲", "a")
        func scope(_ text: String) -> SessionSelection {
            SessionSelection(text, devices: [mac], sessions: [session], online: ["m"], projects: [:])
        }
        for text in ["继续甲乙项目", "继续乙项目，参考甲", "继续「甲乙」项目", "继续项目：丙，参考甲",
                     "Continue project missing, compare 甲"] {
            XCTAssertEqual(scope(text).issue, "project_missing", text)
        }
        for text in ["继续甲项目", "继续「甲」项目", "继续项目：甲", "继续主电脑上的项目", "继续OMP项目"] {
            XCTAssertEqual(scope(text).choices.map(\.id), [session.id], text)
        }
    }

    func testIncompleteInventoryNeedsExplicitDestination() {
        let cloud = device("Cloud", "c", role: "secondary")
        let row = item(cloud, "web", "a")
        func scope(_ text: String, pinned: LocatedSession? = nil) -> SessionSelection {
            SessionSelection(text, devices: [mac, cloud], sessions: [row], online: ["c"], projects: [:],
                             pinned: pinned, unscanned: ["m"])
        }
        XCTAssertEqual(scope("继续 web").issue, "session_scan_pending")
        XCTAssertEqual(scope("继续刚才的工作").issue, "session_scan_pending")
        XCTAssertEqual(scope("在主电脑上继续").issue, "device_missing")
        XCTAssertEqual(scope("在 Cloud 上继续").choices.map(\.id), [row.id])
        XCTAssertEqual(scope("继续 web", pinned: row).choices.map(\.id), [row.id])
    }

    func testQuotedProjectsAreNotToolOrDeviceSelectors() throws {
        let cloud = device("Cloud", "c", role: "secondary")
        let omp = device("OMP", "o", role: "secondary")
        let machines = [mac, cloud, omp]
        let rows = [item(mac, "Cloud", "a"), item(mac, "Codex CLI", "b"),
                    item(mac, "OMP", "c", tool: "Claude Code"),
                    item(mac, "智能体主机", "d"), item(cloud, "Mac", "e"),
                    item(omp, "Cloud Copy", "f")]
        func scope(_ text: String, pinned: LocatedSession? = nil) -> SessionSelection {
            SessionSelection(text, devices: machines, sessions: rows, online: ["m", "c", "o"],
                             projects: [:], pinned: pinned)
        }
        for (text, index) in [
            ("继续「Cloud」项目", 0), ("在 Mac 上用 OMP 继续项目：“Cloud”", 0),
            ("用 OMP 继续「Codex CLI」项目", 1), ("继续项目：\"omp\"", 2),
            ("Continue project \"Codex CLI\"", 1), ("继续「智能体主机」项目", 3),
            ("在 Cloud 上继续「Mac」项目", 4), ("继续「Cloud Copy」项目", 5),
            ("继续『Cloud』项目", 0), ("用 OMP 继续项目『Codex CLI』", 1),
        ] {
            let match = scope(text)
            XCTAssertNil(match.issue, text)
            XCTAssertEqual(match.choices.map(\.id), [rows[index].id], text)
            XCTAssertEqual(match.prompt, text.hasPrefix("Continue") ? "Continue" : "继续", text)
        }
        XCTAssertEqual(scope("继续「Cloud」项目和「Mac」项目").issue, "ambiguous_project")
        XCTAssertEqual(scope("继续「Cloud」项目和「Missing」项目").issue, "project_missing")
        for bad in ["继续项目「Cloud", "继续项目：“Mac」", "Continue project \"Cloud", "继续「」项目",
                    "继续项目『Cloud", "继续项目『Mac」"] {
            XCTAssertEqual(scope(bad).issue, "project_missing", bad)
        }
        XCTAssertFalse(SessionSelection.requestsHost("继续「智能体主机」项目"))
        XCTAssertTrue(SessionSelection.requestsHost("在智能体主机上继续「Cloud」项目"))
        XCTAssertEqual(scope("继续「Cloud」项目", pinned: rows[1]).issue, "session_conflict")
        XCTAssertEqual(scope("继续「Cloud」项目，用 OMP 和 Claude Code").issue, "ambiguous_tool")
        XCTAssertEqual(scope("在 Mac 上继续「Cloud」项目，交给 Cloud").issue, "ambiguous_device")
        XCTAssertEqual(scope("用 OMP 继续「OMP」项目").choices.count, 0)
        XCTAssertEqual(scope("在 Mac 上用 OMP 继续").choices.count, 3)
        XCTAssertTrue(SessionSelection.destinations(in: "继续「Cloud」项目", devices: machines).isEmpty)
        XCTAssertEqual(SessionSelection.destinations(in: "在 Mac 上用 OMP 继续「Cloud」项目",
                                                     devices: machines), [mac])
    }

    func testVersionBindingSurvivesRetryAndIsAbsentOnLegacyNodes() throws {
        func wire(_ input: Submission) throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(input)) as? [String: Any])
        }
        var task = Submission(thread: UUID().uuidString, prompt: "继续", ref: rows[0].id,
                              mode: .autonomous, automatic: [], project: "web")
        XCTAssertNil(try wire(task)["sessionUpdated"])
        task.sessionUpdated = 1_797_970_200.375
        let plan = ApprovalPlan(mode: .assisted, requestConfirmation: true, action: "resume", allowed: false)
        let retry = task.restrictedForRetry(plan, stillCollecting: false)
        XCTAssertEqual(try wire(retry)["sessionUpdated"] as? Double, task.sessionUpdated)
        XCTAssertEqual(retry.id, task.id)
        let chat = Submission(thread: task.thread, prompt: "Hello", ref: nil, mode: .autonomous,
                              automatic: [], sessionUpdated: task.sessionUpdated)
        XCTAssertNil(try wire(chat)["sessionUpdated"])
    }

    func testPreviewCannotChooseAnOlderIdleSession() {
        let recent = item(mac, "web", "a", updated: 230)
        let older = item(mac, "web", "b", updated: 180)
        let list = [older, recent]
        let scope = SessionSelection("继续 web", devices: [mac], sessions: list, online: ["m"], projects: [:])
        XCTAssertThrowsError(try scope.target(for: older.id, current: list, online: ["m"]))
        XCTAssertNoThrow(try scope.target(for: recent.id, current: list, online: ["m"]))
    }

    func testNamedToolsAreFilteredLocallyBeforeSendingMetadata() {
        for (text, expected) in [
            ("继续Codex桌面版", "Codex App"), ("继续 Codex CLI", "Codex CLI"),
            ("继续ClaudeCode项目", "Claude Code"), ("Continue Oh My Pi", "OMP"),
            ("接续dsh", "DeepSeek Harness"), ("接着DeepSeek Harness", "DeepSeek Harness")
        ] {
            let match = SessionSelection.toolNames(in: text)
            XCTAssertFalse(match.ambiguous)
            XCTAssertEqual(match.names, [expected])
        }
        XCTAssertTrue(SessionSelection.toolNames(in: "Codex CLI and Codex App").ambiguous)
        XCTAssertFalse(SessionSelection.toolNames(in: "继续Codex").ambiguous)
        XCTAssertTrue(SessionSelection.toolNames(in: "omp-server mydsh app_codex").names.isEmpty)
        XCTAssertTrue(select("继续 Codex CLI").choices.isEmpty)
        XCTAssertEqual(select("继续 OMP 和 Codex").issue, "ambiguous_tool")
        XCTAssertEqual(select("继续 OMP").choices.count, rows.count)
    }

    func testOnlyUniqueRecentBusySessionCanBeOffered() throws {
        func active(_ ref: String, _ time: Double, allow: Bool? = true) -> LocatedSession {
            let session = AgentSession(ref: ref, tool: "OMP", project: "web", state: "busy",
                                       updated: time, resumable: false, canWaitForIdle: allow)
            return LocatedSession(device: mac, session: session)
        }
        func scope(_ choices: [LocatedSession]) -> SessionSelection {
            SessionSelection("继续 OMP", devices: [mac], sessions: choices, online: ["m"], projects: [:])
        }
        let latest = active("a", 200)
        let first = active("b", 140)
        let choices = [latest, first]
        let selection = scope(choices)
        XCTAssertEqual(try selection.busyTarget(for: "a", current: choices, online: ["m"]).id, latest.id)
        XCTAssertThrowsError(try selection.target(for: "a", current: choices, online: ["m"]))
        XCTAssertThrowsError(try selection.busyTarget(for: "a", current: choices, online: []))
        XCTAssertThrowsError(try selection.busyTarget(for: "b", current: choices, online: ["m"]))
        XCTAssertThrowsError(try selection.busyTarget(for: "a", current: [active("a", 201)], online: ["m"]))
        for group in [[active("a", 200, allow: nil)], [latest, latest], [latest, active("c", 190)]] {
            XCTAssertThrowsError(try scope(group).busyTarget(for: "a", current: group, online: ["m"]))
        }
        let decoded = try JSONDecoder().decode(Route.self, from: Data(#"{"action":"blocked","reason":"session_busy"}"#.utf8))
        XCTAssertNil(decoded.busyRef)
    }

    func testExplicitComputerDisambiguatesOnlyAcrossDistinctPairings() throws {
        let first = item(mac, "shared", "a", updated: 100)
        let other = item(mini, "shared", "a", updated: 200)
        let all = [other, first]
        let online: Set<String> = ["m", "n"]
        func pick(_ text: String) -> SessionSelection {
            SessionSelection(text, devices: [mac, mini], sessions: all, online: online, projects: [:])
        }
        XCTAssertEqual(pick("继续 shared 项目").issue, "ambiguous_device")
        XCTAssertEqual(pick("继续").issue, "ambiguous_device")
        XCTAssertThrowsError(try pick("继续").target(for: first.id, current: all, online: online))
        for row in all {
            let scope = pick("在 \(row.device.name) 上继续 shared 项目")
            XCTAssertEqual(try scope.target(for: row.id, current: all, online: online).device.client,
                           row.device.client)
            let others = all.filter { $0.device.client != row.device.client }
            XCTAssertThrowsError(try scope.target(for: row.id, current: others, online: online))
            XCTAssertThrowsError(try scope.target(for: row.id, current: all + [row], online: online))
        }
        let active = LocatedSession(device: mac, session: AgentSession(
            ref: first.id, tool: "OMP", project: "shared", state: "busy", updated: 100,
            resumable: false, canWaitForIdle: true))
        let busy = SessionSelection("在 Mac 上继续 shared 项目", devices: [mac, mini],
                                    sessions: [other, active], online: online, projects: [:])
        XCTAssertEqual(try busy.busyTarget(for: first.id, current: [other, active], online: online).device.client,
                       mac.client)
        XCTAssertThrowsError(try busy.busyTarget(for: first.id, current: [other], online: online))
        let middle = (1...399).map { number in
            LocatedSession(device: mac, session: AgentSession(
                ref: String(format: "%032x", number), tool: "OMP", project: "web",
                state: "idle", updated: 120, resumable: true))
        }
        let longList = [other] + middle + [first]
        let limited = SessionSelection("继续", devices: [mac, mini], sessions: longList,
                                       online: online, projects: [:])
        XCTAssertEqual(limited.issue, "ambiguous_device")
        XCTAssertTrue(limited.choices.isEmpty)
        XCTAssertThrowsError(try limited.target(for: other.id, current: longList, online: online))
        let clear = SessionSelection("继续", devices: [mac, mini], sessions: [other] + middle,
                                     online: online, projects: [:])
        XCTAssertEqual(clear.choices.count, 400)
        XCTAssertEqual(try clear.target(for: other.id, current: [other] + middle, online: online).device.id, mini.id)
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
