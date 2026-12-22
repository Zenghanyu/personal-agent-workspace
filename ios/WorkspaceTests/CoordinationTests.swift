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
        guard replies || simulator == "Workspace Plan QA" || simulator == "Workspace Plan Alerts QA" else {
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
        XCTAssertEqual(options.map(\.checksPlanSession), [false, true])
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

    func testOnlyImmediateResumesPinTheVersionOnTheExecutingDevice() throws {
        var capable = targets
        for i in capable.indices {
            capable[i].checksPlanSession = true
            capable[i].supportsTriggers = true
        }
        func make(_ steps: [PlanDraftStep], at: Int? = nil, after: PlanPrerequisite? = nil) throws -> PlanLaunch {
            try PlanLaunch(host: host, title: "QA", hours: 1, steps: steps, targets: capable,
                           collectFiles: false, omitMemory: false, startAt: at, previous: after) { target, ask in
                ApprovalPlan(mode: .autonomous, requestConfirmation: ask, action: target.action, allowed: true)
            }
        }
        var steps = draft()
        steps.append(PlanDraftStep(prompt: "later", target: steps[0].target, after: [steps[1].id]))
        let plan = try make(steps)
        XCTAssertEqual(plan.items.map(\.immediateResume), [true, false, false])
        XCTAssertEqual(plan.items.map(\.task.sessionUpdated), [34, nil, nil])
        let outline = String(decoding: try JSONEncoder().encode(plan.outline), as: UTF8.self)
        XCTAssertFalse(outline.contains("sessionUpdated"))
        func fields(_ launch: PlanLaunch) throws -> [String: Any] {
            let assignment = launch.assignment(launch.items[0], expires: 4000)
            let data = try JSONEncoder().encode(assignment)
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            return try XCTUnwrap(payload["task"] as? [String: Any])
        }
        XCTAssertEqual(try fields(plan)["sessionUpdated"] as? Double, 34)
        XCTAssertNil(try fields(launch())["sessionUpdated"])
        XCTAssertNil(try fields(make(steps, at: Int(Date.now.timeIntervalSince1970) + 600))["sessionUpdated"])
        let gate = PlanPrerequisite(id: UUID().uuidString.lowercased(), title: "Earlier")
        XCTAssertNil(try fields(make(steps, after: gate))["sessionUpdated"])
        steps[0].waitForIdle = true
        XCTAssertNil(try fields(make(steps))["sessionUpdated"])
    }

    private func launch(_ steps: [PlanDraftStep]? = nil, startAt: Int? = nil) throws -> PlanLaunch {
        try PlanLaunch(host: host, title: "Workspace", hours: 6, steps: steps ?? draft(), targets: targets,
                       collectFiles: true, omitMemory: true, startAt: startAt) { target, ask in
            ApprovalPlan(mode: .autonomous, requestConfirmation: ask, action: target.action, allowed: true)
        }
    }

    private struct Sample {
        let step: PlanRecord.Step
        let item: WorkItem
    }

    private func sample(_ target: PlanTarget, id: String = UUID().uuidString.lowercased(),
                        attempt: Int = 1, tokens: Int? = nil, state: String = "completed",
                        issue: String? = nil, after: [String] = []) -> Sample {
        let job = attempt == 1 ? id : UUID().uuidString.lowercased()
        let step = PlanRecord.Step(id: id, target: target.device.planIdentity, tool: target.tool,
                                   project: target.project, after: after, attempt: attempt, state: state,
                                   issue: issue, job: job, seen: nil, updated: 910, blocked: false)
        let item = WorkItem(id: job, thread: id, prompt: "private prompt", action: target.action,
                            mode: "autonomous", state: state, ref: target.session?.ref, project: target.project,
                            result: "private answer", error: "private error", created: 900, updated: 910,
                            started: 905, tokens: tokens, output: target.offersFiles ? "ready" : nil)
        return Sample(step: step, item: item)
    }

    private func board(_ steps: [PlanRecord.Step], id: String = UUID().uuidString.lowercased()) -> PlanRecord {
        PlanRecord(id: id, title: "private plan", phase: "running", created: 900, expires: 20_000, steps: steps)
    }

    func testReportRechecksPairingAndDiscardsEarlierAttempts() {
        let mac = targets[1].device
        let first = sample(targets[1], tokens: 51, state: "failed")
        let next = sample(targets[1], id: first.step.id, attempt: 2, tokens: 7)
        var results = PlanResults()
        results.record(first.item, for: first.step, on: host)
        XCTAssertNil(results.item(for: first.step, on: mac))
        results.record(first.item, for: first.step, on: mac)
        XCTAssertEqual(results.item(for: first.step, on: mac), first.item)
        XCTAssertNil(results.item(for: next.step, on: mac))
        results.record(next.item, for: next.step, on: mac)
        results.record(first.item, for: next.step, on: mac)
        XCTAssertEqual(results.item(for: next.step, on: mac), next.item)
        let newPair = Device(id: mac.id, name: mac.name, role: mac.role, platform: mac.platform,
                             client: "replacement", address: mac.address, grants: mac.grants)
        XCTAssertNil(results.item(for: next.step, on: newPair))
        var revoked = mac
        revoked.grants = ["sessions"]
        XCTAssertNil(results.item(for: next.step, on: revoked))
        results.retain(board([next.step]), devices: [revoked])
        XCTAssertNil(results.item(for: next.step, on: mac))
    }

    func testReportTotalsIdentifyMissingOfflineAndInvalidUsage() {
        let mac = targets[1].device
        let a = sample(targets[1])
        let b = sample(targets[0], tokens: 9)
        let c = sample(targets[0], tokens: -2)
        var results = PlanResults()
        results.record(a.item, for: a.step, on: mac)
        results.record(b.item, for: b.step, on: host)
        results.record(c.item, for: c.step, on: host)
        func report(_ clients: Set<String>, extra: [PlanRecord.Step] = []) -> PlanReport {
            PlanReport(plan: board([a.step,b.step,c.step] + extra), devices: [mac, host],
                       connected: clients, results: results)
        }
        let offline = report([mac.client])
        XCTAssertEqual(offline.expected, 3)
        XCTAssertEqual(offline.received, 1)
        XCTAssertEqual(offline.reported, 0)
        XCTAssertNil(offline.tokens)
        XCTAssertEqual(offline.durations, [5])
        XCTAssertNil(offline.rows[1].item)
        let both = report([mac.client,host.client])
        XCTAssertEqual(both.received, 3)
        XCTAssertEqual(both.reported, 1)
        XCTAssertEqual(both.tokens, 9)
        XCTAssertEqual(both.durations.reduce(0,+), 15)
        XCTAssertFalse(c.item.summary.contains("tokens"))
        XCTAssertEqual(WorkItem.timeLabel(0.14), "不到 1 秒")
        XCTAssertEqual(WorkItem.timeLabel(1), "1 秒")
        let huge = sample(targets[0], tokens: .max)
        results.record(huge.item, for: huge.step, on: host)
        XCTAssertNil(report([host.client], extra: [huge.step]).tokens)
    }

    func testReportOnlyShowsTheCurrentJobProjectAndToolFiles() {
        let a = sample(targets[1])
        let b = sample(targets[1], id: a.step.id, attempt: 2)
        func file(_ job: String, _ project: String, _ tool: String) -> Delivery {
            Delivery(id: UUID().uuidString, name: "Confidential", sha256: "hash", size: 42, modified: 2,
                     job: job, project: project, tool: tool, published: 2)
        }
        let good = file(b.item.id, "QA", "OMP")
        let index = DeliveryCatalog(files: [good, file(a.item.id, "QA", "OMP"), file(b.item.id, "QA", "Codex CLI"),
                                            file(b.item.id, "different", "OMP")], checked: Date())
        XCTAssertEqual(index.outputs(of: b.item, tool: "OMP"), [good])
    }

    func testDiagnosisUsesOnlyBoardStatusAndExpiresOnChanges() throws {
        let a = sample(targets[1], state: "failed", issue: "private raw exception")
        let b = sample(targets[0], state: "ready", after: [a.step.id])
        let original = try board([a.step, b.step]).checked()
        let policy = ApprovalPlan(mode: .custom, requestConfirmation: false, action: "chat", allowed: true)
        let diagnosis = PlanDiagnosis(plan: original, approval: policy)
        let body = String(decoding: try JSONEncoder().encode(diagnosis.request), as: UTF8.self)
        for value in ["private", "QA", "Mac", "Host", "OMP", "OpenClaw", a.step.target, a.step.id,
                      original.id, a.item.ref!, b.item.id] {
            XCTAssertFalse(body.contains(value), value)
        }
        XCTAssertTrue(diagnosis.request.omitMemory)
        XCTAssertNil(diagnosis.request.ref)
        XCTAssertEqual(diagnosis.request.intent, "chat")
        XCTAssertTrue(diagnosis.request.prompt.contains("依赖步骤 1"))
        XCTAssertTrue(diagnosis.matches(original, approval: policy))
        let changed = sample(targets[1], id: a.step.id, attempt: 2, state: "failed")
        XCTAssertFalse(diagnosis.matches(board([changed.step,b.step], id: original.id), approval: policy))
        let restricted = ApprovalPlan(mode: .custom, requestConfirmation: false, action: "chat", allowed: false)
        XCTAssertFalse(diagnosis.matches(original, approval: restricted))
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

    func testAssistantWaitBindsDraftPairingAndApproval() throws {
        let original = Conversation()
        let text = "继续 OMP"
        let worker = targets[1].device
        let busy = AgentSession(ref: targets[1].session!.ref, tool: "OMP", project: "QA",
                                state: "busy", updated: 30, resumable: false, canWaitForIdle: true)
        let found = LocatedSession(device: worker, session: busy)
        let blocked = PlanTarget(device: worker, session: busy, offersFiles: true, supportsTriggers: true)
        let ask = ApprovalPlan(mode: .assisted, requestConfirmation: true, action: "resume", allowed: false)
        let auto = ApprovalPlan(mode: .autonomous, requestConfirmation: false, action: "resume", allowed: true)
        func suggestion(_ options: [PlanTarget], _ policy: ApprovalPlan) -> SessionWait? {
            SessionWait(host: host, targets: options, session: found, origin: original,
                        text: text, policy: policy, collect: true)
        }
        XCTAssertNil(suggestion([], auto))
        XCTAssertNil(suggestion([blocked, blocked], auto))
        var old = blocked
        old.supportsTriggers = false
        XCTAssertNil(suggestion([old], auto))
        let offer = try XCTUnwrap(suggestion([blocked], ask))
        var free = targets[1]
        free.supportsTriggers = true
        XCTAssertNotNil(offer.current(host: host, targets: [free], conversation: original, text: text))
        XCTAssertNil(offer.current(host: host, targets: [free], conversation: Conversation(), text: text))
        XCTAssertNil(offer.current(host: host, targets: [free], conversation: original, text: "changed"))
        XCTAssertNil(offer.current(host: nil, targets: [free], conversation: original, text: text))
        let other = AgentSession(ref: busy.ref, tool: "OMP", project: "Another",
                                 state: "idle", updated: 40, resumable: true)
        let wrong = PlanTarget(device: worker, session: other, offersFiles: true, supportsTriggers: true)
        XCTAssertNil(offer.current(host: host, targets: [wrong], conversation: original, text: text))
        let plan = try offer.launch(free, policy: auto, collecting: true)
        XCTAssertEqual(plan.hours, 6)
        XCTAssertEqual(plan.items.count, 1)
        XCTAssertTrue(plan.items[0].waitForIdle)
        XCTAssertTrue(plan.items[0].task.collect)
        XCTAssertEqual(plan.items[0].task.ref, busy.ref)
        XCTAssertEqual(plan.items[0].task.prompt, text)
        XCTAssertFalse(plan.items[0].task.wouldStart)
        XCTAssertTrue(offer.permits(plan, on: blocked, policy: auto, collecting: true))
        XCTAssertFalse(offer.permits(plan, on: wrong, policy: auto, collecting: true))
        XCTAssertFalse(offer.permits(plan, on: free, policy: auto, collecting: false))
        let automatic = try XCTUnwrap(suggestion([blocked], auto))
        let fast = try automatic.launch(blocked, policy: auto, collecting: false)
        XCTAssertTrue(fast.items[0].task.wouldStart)
        XCTAssertFalse(automatic.permits(fast, on: free, policy: ask, collecting: true))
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
