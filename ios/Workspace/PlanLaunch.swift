import CryptoKit
import Foundation

struct PlanLaunch: Identifiable, Sendable {
    struct Step: Encodable, Sendable {
        let id, target, tool, proof, lane: String
        let project: String?
        let after: [String]
        let waitForIdle: Bool?
    }

    struct Outline: Encodable, Sendable {
        let id, title: String
        let hours: Int
        let startAt: Int?
        let afterPlan: String?
        let steps: [Step]
    }

    struct Assignment: Encodable, Sendable {
        let plan, coordinator, token, tool: String
        let expires: Double
        let startAt: Int?
        let afterPlan: String?
        let waitForIdle: Bool?
        let task: Submission
    }

    struct Item: Identifiable, Sendable {
        let target: PlanTarget
        let task: Submission
        let token: String
        let after: [String]
        let waitForIdle: Bool
        let immediateResume: Bool
        var id: String { task.id }

        var metadata: Step {
            func hash(_ value: String) -> String {
                SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
            }
            return Step(id: id, target: target.device.planIdentity, tool: target.tool,
                        proof: hash(token), lane: hash(task.ref ?? id), project: task.project, after: after,
                        waitForIdle: waitForIdle ? true : nil)
        }
    }

    struct Receipt: Decodable { let accepted: Bool }

    let host: Device
    let id = UUID().uuidString.lowercased()
    let title: String
    let hours: Int
    let startAt: Int?
    let previous: PlanPrerequisite?
    let items: [Item]

    var outline: Outline {
        Outline(id: id, title: title, hours: hours, startAt: startAt, afterPlan: previous?.id,
                steps: items.map(\.metadata))
    }

    init(host: Device, title: String, hours: Int, steps: [PlanDraftStep], targets: [PlanTarget],
         collectFiles: Bool, omitMemory: Bool, startAt: Int? = nil,
         previous: PlanPrerequisite? = nil,
         approval: (PlanTarget, Bool) -> ApprovalPlan) throws {
        try PlanDraftStep.validate(steps, among: targets, triggered: previous != nil || (steps.count == 1 && startAt != nil))
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...80).contains(name.unicodeScalars.count), (1...24).contains(hours),
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw WorkFailure(code: "plan_changed") }
        self.host = host
        self.title = name
        self.hours = hours
        if let startAt {
            let delay = Double(startAt) - Date.now.timeIntervalSince1970
            guard delay > 0, delay <= Double(hours * 3600 - 300) else {
                throw WorkFailure(code: "invalid_start_time")
            }
        }
        self.startAt = startAt
        self.previous = previous
        // Editing a cancelled draft must never reuse its server-side task identifiers.
        let ids = Dictionary(uniqueKeysWithValues: steps.map { ($0.id, UUID().uuidString.lowercased()) })
        self.items = try steps.map { step in
            guard let target = targets.first(where: { $0.id == step.target }), let key = ids[step.id] else {
                throw WorkFailure(code: "choose_agent")
            }
            let rule = approval(target, step.ask)
            let token = SymmetricKey(size: .bits256).withUnsafeBytes { data in
                data.map { String(format: "%02x", $0) }.joined()
            }
            // A deferred step may intentionally continue a later turn of this session.
            let immediate = target.session != nil && step.after.isEmpty && !step.waitForIdle &&
                startAt == nil && previous == nil
            let task = Submission(id: key, thread: key, prompt: step.text,
                                  ref: target.session?.ref, mode: rule.mode, automatic: rule.automatic,
                                  project: target.project, collect: collectFiles && target.offersFiles,
                                  omitMemory: omitMemory && target.session == nil,
                                  sessionUpdated: immediate && target.checksPlanSession ? target.session?.updated : nil)
            return Item(target: target, task: task, token: token,
                        after: steps.map(\.id).filter(step.after.contains).compactMap { ids[$0] },
                        waitForIdle: step.waitForIdle, immediateResume: immediate)
        }
    }

    func assignment(_ item: Item, expires: Double) -> Assignment {
        Assignment(plan: id, coordinator: host.cacheMarker, token: item.token, tool: item.target.tool,
                   expires: expires, startAt: startAt, afterPlan: previous?.id,
                   waitForIdle: item.waitForIdle ? true : nil, task: item.task)
    }

    func verify(_ record: PlanRecord) throws {
        let checked = try record.checked(id)
        guard checked.title == title, checked.steps.count == items.count, checked.startAt == startAt,
              checked.afterPlan == previous?.id, checked.previousTitle == previous?.title,
              zip(checked.steps, items).allSatisfy({ step, item in
                  step.id == item.id && step.target == item.target.device.planIdentity &&
                      step.tool == item.target.tool && step.project == item.target.project &&
                      step.after == item.after && (step.waitForIdle == true) == item.waitForIdle
              }) else { throw NodeError.reply }
    }

    enum Outcome {
        case submitted(PlanRecord)
        case uncertain
    }

    /// No retry on ambiguous activation. The original plan is recoverable in Activity.
    func publish(using transport: any PlanTransport = PairedPlanTransport()) async throws -> Outcome {
        if let startAt, Double(startAt) <= Date.now.timeIntervalSince1970 {
            throw WorkFailure(code: "invalid_start_time")
        }
        let created = try await transport.create(outline, on: host)
        try verify(created)
        if created.phase != "draft" { return .submitted(created) }
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for item in items {
                    let body = assignment(item, expires: created.expires)
                    group.addTask {
                        try Task.checkCancellation()
                        try await transport.register(body, on: item.target.device)
                    }
                }
                try await group.waitForAll()
            }
            try Task.checkCancellation()
        } catch {
            // No requests have been made to start. Expiry is the fallback if the host is offline.
            _ = try? await transport.control(id, on: host, operation: "cancel")
            throw error
        }
        do {
            let started = try await transport.control(id, on: host, operation: "start")
            try verify(started)
            guard started.phase != "draft" else { return .uncertain }
            return .submitted(started)
        } catch {
            if let current = try? await transport.control(id, on: host, operation: nil),
               (try? verify(current)) != nil, current.phase != "draft" {
                return .submitted(current)
            }
            return .uncertain
        }
    }
}

protocol PlanTransport: Sendable {
    func create(_ plan: PlanLaunch.Outline, on host: Device) async throws -> PlanRecord
    func register(_ body: PlanLaunch.Assignment, on target: Device) async throws
    func control(_ id: String, on host: Device, operation: String?) async throws -> PlanRecord
}

struct PairedPlanTransport: PlanTransport {
    func create(_ plan: PlanLaunch.Outline, on host: Device) async throws -> PlanRecord {
        try await Node(host).post("plans", plan)
    }

    func register(_ body: PlanLaunch.Assignment, on target: Device) async throws {
        let receipt: PlanLaunch.Receipt = try await Node(target).post("plan-holds", body)
        guard receipt.accepted else { throw NodeError.reply }
    }

    func control(_ id: String, on host: Device, operation: String?) async throws -> PlanRecord {
        try await Node(host).plan(id, control: operation.map { PlanControl(operation: $0) })
    }
}
