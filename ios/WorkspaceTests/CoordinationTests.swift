import XCTest
@testable import Workspace

private actor BoardFixture: PlanTransport {
    enum Event { case ok, rejectWorker, lostResponse, offline, tamper }
    var attempts: [String] = []
    var registered: [(String,String)] = []
    let event: Event
    var plan: PlanLaunch.Outline?

    init(_ event: Event) { self.event = event }

    private func record(_ phase: String, _ p: PlanLaunch.Outline) -> PlanRecord {
        let steps = p.steps.map { step in
            PlanRecord.Step(id: step.id, target: step.target, tool: step.tool,
                            project: step.project, after: step.after, attempt: 1, state: "pending",
                            issue: nil, job: nil, seen: nil, updated: 900, blocked: false)
        }
        return PlanRecord(id: p.id, title: event == .tamper ? "unexpected" : p.title,
                          phase: phase, created: 900, expires: 20_000, steps: steps)
    }

    func create(_ value: PlanLaunch.Outline, on host: Device) async throws -> PlanRecord {
        plan = value
        return record("draft", value)
    }
    func register(_ body: PlanLaunch.Assignment, on target: Device) async throws {
        if event == .rejectWorker && body.tool == "OMP" { throw NodeError.reply }
        registered.append((target.id, body.task.prompt))
    }
    func control(_ id: String, on host: Device, operation: String?) async throws -> PlanRecord {
        attempts.append(operation ?? "check")
        guard let plan, id == plan.id else { throw NodeError.reply }
        if event == .offline || (event == .lostResponse && operation == "start") { throw NodeError.reply }
        return record(operation == "cancel" ? "cancelled" : "running", plan)
    }
}

final class CoordinationTests: XCTestCase {
    #if targetEnvironment(simulator)
    @MainActor func testPreparePlanFixture() async throws {
        let simulator = ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"]
        let replies = simulator == "Workspace Replies QA"
        guard replies || simulator == "Workspace Plan QA" else {
            throw XCTSkip("Dedicated multi-node fixture required")
        }
        let fleet = Fleet()
        let expected = ["Plan Host QA", "Plan Mac QA"]
        for existing in fleet.devices {
            guard expected.contains(existing.name), try existing.address.checkedURL().host == "127.0.0.1"
            else { throw NodeError.identity }
        }
        for (i, name) in expected.enumerated() where !fleet.devices.contains(where: { $0.name == name }) {
            let invite = try disposableInvite(i == 0 ? "WorkspacePlanHost.json" : "WorkspacePlanWorker.json")
            let grantSet: Set<String> = replies ? ["sessions","replies"] : ["sessions","resume","files"]
            guard invite.name == name, try invite.address.checkedURL().host == "127.0.0.1",
                  Set(invite.grants ?? []) == (i == 0 ? ["chat"] : grantSet)
            else { throw NodeError.invite }
            try await fleet.pair(invite)
        }
        await fleet.refresh()
        let coordinator = try XCTUnwrap(fleet.coordinator)
        XCTAssertEqual(fleet.devices.count, 2)
        if replies {
            let work = try XCTUnwrap(fleet.sessions.first)
            XCTAssertTrue(SessionReplies.allowed(on: work.device))
            XCTAssertFalse(work.session.resumable)
            XCTAssertEqual(work.session.tool, "OMP")
            return
        }
        let options = fleet.planTargets(on: coordinator)
        XCTAssertEqual(options.map(\.tool), ["OpenClaw","OMP"])
        XCTAssertTrue(options.allSatisfy(\.available))
        XCTAssertTrue(options.allSatisfy(\.supportsTriggers))
        XCTAssertEqual(options.map(\.canWait), [false, true])
    }
    #endif

    private var host: Device {
        Device(id: "gateway", name: "Host", role: "host", platform: "Linux", client: "host-pairing",
               address: NodeAddress(endpoint: "https://127.0.0.1:17471", pin: String(repeating: "a", count: 64)),
               grants: ["chat"])
    }

    private var targets: [PlanTarget] {
        let mac = Device(id: "primary", name: "Mac", role: "primary", platform: "Darwin", client: "mac-pairing",
                         address: NodeAddress(endpoint: "https://127.0.0.1:17472", pin: String(repeating: "b", count: 64)),
                         grants: ["sessions", "resume", "files"])
        let session = AgentSession(ref: String(repeating: "d", count: 32), tool: "OMP", project: "QA",
                                   state: "idle", updated: 34, resumable: true)
        return [PlanTarget(device: host, session: nil, offersFiles: false),
                PlanTarget(device: mac, session: session, offersFiles: true)]
    }

    private func draft() -> [PlanDraftStep] {
        let first = PlanDraftStep(prompt: "private task", target: targets[1].id, ask: true)
        return [first, PlanDraftStep(prompt: "write a guide", target: targets[0].id, after: [first.id])]
    }

    private func launch(_ steps: [PlanDraftStep]? = nil, startAt: Int? = nil) throws -> PlanLaunch {
        try PlanLaunch(host: host, title: "Workspace", hours: 6, steps: steps ?? draft(), targets: targets,
                       collectFiles: true, omitMemory: true, startAt: startAt) { target, ask in
            ApprovalPlan(mode: .autonomous, requestConfirmation: ask, action: target.action, allowed: true)
        }
    }

    func testScheduleBindsEveryWorkerAndRejectsAnOlderHost() async throws {
        let now = Int(Date.now.timeIntervalSince1970)
        let scheduled = try launch(startAt: now + 900)
        XCTAssertEqual(scheduled.outline.startAt, now + 900)
        for item in scheduled.items {
            let assignment = scheduled.assignment(item, expires: Double(now + 3600))
            XCTAssertEqual(assignment.startAt, scheduled.outline.startAt)
        }
        XCTAssertThrowsError(try launch(startAt: now - 1))
        XCTAssertThrowsError(try launch(startAt: now + 6 * 3600 - 60))
        let immediate = try launch()
        let payload = try JSONEncoder().encode(immediate.outline)
        XCTAssertFalse(String(decoding: payload, as: UTF8.self).contains("startAt"))
        let older = BoardFixture(.ok)
        do {
            _ = try await scheduled.publish(using: older)
            XCTFail("Missing schedule must block registration")
        } catch NodeError.reply {}
        let registered = await older.registered
        XCTAssertTrue(registered.isEmpty)
        let draft = try await older.create(scheduled.outline, on: host)
        var record = PlanRecord(id: scheduled.id, title: scheduled.title, phase: "draft",
                                created: Double(now), expires: Double(now + 3600),
                                steps: draft.steps, startAt: now + 900)
        XCTAssertNoThrow(try scheduled.verify(record))
        record.startAt = now + 901
        XCTAssertThrowsError(try scheduled.verify(record))
        record.startAt = now + 3500
        XCTAssertThrowsError(try record.checked())
    }

    func testIdleWaitMustBeExplicitAndSupported() throws {
        func target(_ state: String, allowed: Bool?) -> PlanTarget {
            let session = AgentSession(ref: targets[1].session!.ref, tool: "OMP", project: "QA",
                                       state: state, updated: 35, resumable: false, canWaitForIdle: allowed)
            return PlanTarget(device: targets[1].device, session: session, offersFiles: false, supportsTriggers: true)
        }
        let busy = target("busy", allowed: true)
        var step = draft()[0]
        XCTAssertFalse(busy.available)
        XCTAssertFalse(busy.usable(waitForIdle: false))
        XCTAssertTrue(busy.usable(waitForIdle: true))
        XCTAssertFalse(target("unknown", allowed: true).canWait)
        XCTAssertFalse(target("busy", allowed: nil).canWait)
        XCTAssertThrowsError(try PlanDraftStep.validate([step], among: [busy], triggered: true))
        XCTAssertThrowsError(try PlanDraftStep.validate([step], among: targets, triggered: true))
        step.waitForIdle = true
        XCTAssertNoThrow(try PlanDraftStep.validate([step], among: [busy]))
        XCTAssertThrowsError(try PlanDraftStep.validate([step], among: targets))
        let plain = try launch()
        let outline = String(decoding: try JSONEncoder().encode(plain.outline), as: UTF8.self)
        XCTAssertFalse(outline.contains("afterPlan"))
        XCTAssertFalse(outline.contains("waitForIdle"))
    }

    func testConditionalPlanRejectsMissingOrReplacedGates() async throws {
        let previous = PlanPrerequisite(id: UUID().uuidString.lowercased(), title: "Release prerequisite")
        var target = targets[1]
        target.supportsTriggers = true
        var step = draft()[0]
        step.waitForIdle = true
        let now = Int(Date.now.timeIntervalSince1970)
        let plan = try PlanLaunch(host: host, title: "Next", hours: 1, steps: [step], targets: [target],
                                  collectFiles: false, omitMemory: false, startAt: now + 600,
                                  previous: previous) { target, ask in
            ApprovalPlan(mode: .autonomous, requestConfirmation: ask, action: target.action, allowed: true)
        }
        let item = plan.items[0]
        let assignment = plan.assignment(item, expires: Double(now + 3600))
        XCTAssertEqual(assignment.task.ref, target.session?.ref)
        XCTAssertEqual(assignment.afterPlan, previous.id)
        XCTAssertEqual(assignment.waitForIdle, true)
        XCTAssertEqual(plan.outline.afterPlan, previous.id)
        XCTAssertEqual(plan.outline.steps[0].waitForIdle, true)
        let metadata = String(decoding: try JSONEncoder().encode(plan.outline), as: UTF8.self)
        XCTAssertFalse(metadata.contains(step.text))
        XCTAssertFalse(metadata.contains(previous.title))
        let older = BoardFixture(.ok)
        do {
            _ = try await plan.publish(using: older)
            XCTFail("An incomplete echo must block registration")
        } catch NodeError.reply {}
        let registered = await older.registered
        XCTAssertTrue(registered.isEmpty)
        var ready = PlanRecord.Step(id: item.id, target: target.device.planIdentity, tool: target.tool,
                                    project: target.project, after: [], attempt: 1, state: "ready",
                                    issue: nil, job: nil, seen: nil, updated: Double(now), blocked: false,
                                    waitForIdle: true, waitingForIdle: true)
        func record(_ phase: String) -> PlanRecord {
            PlanRecord(id: plan.id, title: plan.title, phase: phase, created: Double(now), expires: Double(now+3600),
                       steps: [ready], startAt: plan.startAt, afterPlan: previous.id,
                       previousTitle: previous.title, previousCompleted: phase == "running")
        }
        var reply = record("linking")
        XCTAssertNoThrow(try plan.verify(reply))
        XCTAssertTrue(reply.waitingForPrevious)
        XCTAssertFalse(reply.waitingForTime)
        reply.previousCompleted = true
        XCTAssertTrue(reply.waitingForTime)
        XCTAssertTrue(record("running").waitingForIdle)
        reply.afterPlan = UUID().uuidString.lowercased()
        XCTAssertThrowsError(try plan.verify(reply))
        reply.afterPlan = previous.id
        reply.previousTitle = "Different"
        XCTAssertThrowsError(try plan.verify(reply))
        ready.waitForIdle = nil
        XCTAssertThrowsError(try record("linking").checked())
        ready.waitingForIdle = nil
        XCTAssertThrowsError(try plan.verify(record("linking")))
    }

    func testDeviceBindingNoTaskBodyOrBearerInMetadata() throws {
        let steps = draft()
        let value = try launch(steps)
        let outline = value.outline
        let text = String(decoding: try JSONEncoder().encode(outline), as: UTF8.self)
        for key in ["private task","host-pairing","mac-pairing","write a guide",value.items[0].token,
                    value.items[1].token, String(repeating:"d",count:32)] {
            XCTAssertFalse(text.contains(key))
        }
        XCTAssertEqual(outline.steps[0].id, value.items[0].task.thread)
        XCTAssertEqual(outline.steps[1].after, [outline.steps[0].id])
        XCTAssertNotEqual(outline.steps[0].id, try launch(steps).outline.steps[0].id)
        let coding = value.assignment(value.items[0], expires: 20_000)
        XCTAssertEqual(coding.coordinator, host.cacheMarker)
        XCTAssertEqual(coding.task.mode,.assisted)
        XCTAssertTrue(coding.task.collect)
        XCTAssertFalse(coding.task.omitMemory)
        XCTAssertTrue(value.items[1].task.omitMemory)
        XCTAssertFalse(value.items[1].task.collect)
        XCTAssertEqual(value.items[0].token.count,64)
        XCTAssertNotEqual(value.items[0].token, value.items[1].token)
        XCTAssertEqual(outline.steps[0].target,targets[1].device.planIdentity)
    }

    func testNestedDependenciesAndParallelWriters() throws {
        var steps = draft()
        steps.append(PlanDraftStep(prompt:"verify",target:targets[1].id,after:[steps[1].id]))
        XCTAssertNoThrow(try launch(steps))
        steps[2].after = []
        XCTAssertThrowsError(try launch(steps))
        steps[2].target = targets[0].id
        XCTAssertNoThrow(try launch(steps))
        steps[1].after = [steps[2].id]
        XCTAssertThrowsError(try launch(steps))
    }

    func testRejectInvalidCandidateOrOrdering() throws {
        func decode(_ json: String) throws -> [PlanDraftStep] {
            try JSONDecoder().decode(PlanSuggestion.self,from:Data(json.utf8)).draft(among: targets)
        }
        XCTAssertThrowsError(try decode(#"{"steps":[{"prompt":"one","slot":2,"after":[]},{"prompt":"two","after":[0]}]}"#))
        XCTAssertThrowsError(try decode(#"{"steps":[{"prompt":"one","slot":1,"after":[1]},{"prompt":"two","after":[0]}]}"#))
        let steps = try decode(#"{"steps":[{"prompt":"one","slot":1,"after":[]},{"prompt":"two","after":[0]}]}"#)
        XCTAssertEqual(steps[0].target,targets[1].id)
        XCTAssertNil(steps[1].target)
        XCTAssertEqual(steps[1].after, [steps[0].id])
        XCTAssertThrowsError(try launch(steps))
    }

    func testPartialRegistrationNeverStarts() async throws {
        for scenario in [BoardFixture.Event.rejectWorker,.tamper] {
            let transport = BoardFixture(scenario)
            do {
                _ = try await launch().publish(using: transport)
                XCTFail("Expected a rejected plan")
            } catch { }
            let calls = await transport.attempts
            XCTAssertEqual(calls, scenario == .rejectWorker ? ["cancel"] : [])
            if scenario == .tamper {
                let sent = await transport.registered
                XCTAssertTrue(sent.isEmpty)
            }
        }
    }

    func testAmbiguousStartOnlyChecksOriginalStatus() async throws {
        for scenario in [BoardFixture.Event.ok,.offline,.lostResponse] {
            let transport = BoardFixture(scenario)
            let result = try await launch().publish(using: transport)
            if case .uncertain = result { XCTAssertEqual(scenario,.offline) }
            else { XCTAssertNotEqual(scenario,.offline) }
            let calls = await transport.attempts
            XCTAssertEqual(calls, scenario == .ok ? ["start"] : ["start","check"])
            let registered = await transport.registered
            XCTAssertEqual(registered.count,2)
            XCTAssertTrue(registered.contains { $0 == ("primary","private task") })
            XCTAssertTrue(registered.contains { $0 == ("gateway","write a guide") })
        }
    }
}
