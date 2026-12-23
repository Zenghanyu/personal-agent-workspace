import CryptoKit
import Foundation

private func planHash(_ text: String) -> String {
    SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
}

private func canonicalUUID(_ value: String) -> Bool {
    UUID(uuidString: value)?.uuidString.lowercased() == value
}

extension Device {
    var planIdentity: String { planHash(id + "." + client) }
}

struct PlanTarget: Identifiable, Sendable {
    let device: Device
    let session: AgentSession?
    let offersFiles: Bool
    var supportsTriggers = false
    var checksPlanSession = false

    var id: String { device.planIdentity + ":" + (session?.ref ?? "chat") }
    var tool: String { session?.tool ?? "OpenClaw" }
    var project: String? { session?.project }
    var action: String { session == nil ? "chat" : "resume" }
    var name: String { [device.name, project, tool].compactMap { $0 }.joined(separator: " · ") }
    var available: Bool {
        guard let session else { return device.grants.contains("chat") }
        return session.resumable && session.state == "idle" &&
            device.grants.contains("sessions") && device.grants.contains("resume")
    }
    var canWait: Bool {
        guard supportsTriggers, let session, device.grants.contains("sessions"),
              device.grants.contains("resume") else { return false }
        return available || (session.state == "busy" && session.canWaitForIdle == true)
    }
    func usable(waitForIdle: Bool) -> Bool { waitForIdle ? canWait : available }
    var subtitle: String {
        guard let session else { return "独立对话" }
        return session.label + " · " + Date(timeIntervalSince1970: session.updated)
            .formatted(date: .abbreviated, time: .shortened) + " · " + String(session.ref.prefix(6))
    }
}

struct PlanReceipt: Identifiable, Sendable {
    let client, id: String
    let uncertain: Bool
    var fromNotice = false
}

extension Fleet {
    func showPlan(on host: Device, id: String, uncertain: Bool, fromNotice: Bool = false) {
        guard chatHosts.contains(where: { $0.client == host.client && $0.address == host.address }) else { return }
        planBrowserClient = host.client
        planReceipt = PlanReceipt(client: host.client, id: id, uncertain: uncertain, fromNotice: fromNotice)
        displaySessions = false
        activityTab = 3
        selection = 3
    }

    // Opening a previous host's plan never changes the destination for new work.
    var planBrowserHost: Device? {
        guard let client = planBrowserClient else { return host }
        return chatHosts.first { $0.client == client }
    }

    func activeCoordinator(_ device: Device?) -> Device? {
        guard let device, let current = chatHosts.first(where: {
            $0.id == device.id && $0.client == device.client && $0.address == device.address
        }), let status = online[device.id], status.planHost == true, status.grants.contains("chat")
        else { return nil }
        return current
    }

    var coordinator: Device? { activeCoordinator(host) }
    var planBrowserCoordinator: Device? { activeCoordinator(planBrowserHost) }

    func planTargets(on host: Device) -> [PlanTarget] {
        let marker = host.cacheMarker
        let trusted = Set(devices.filter { online[$0.id]?.planTargets?.contains(marker) == true }.map(\.client))
        let chats = devices.filter { trusted.contains($0.client) && $0.grants.contains("chat") }
            .map { PlanTarget(device: $0, session: nil, offersFiles: false) }
        let coding = sessions.filter { trusted.contains($0.device.client) }
            .map { PlanTarget(device: $0.device, session: $0.session, offersFiles: supportsTaskFiles(on: $0.device)) }
        return (chats + coding).map { option in
            var target = option
            target.checksPlanSession = online[target.device.id]?.planSessionVersionCheck == true
            target.supportsTriggers = online[host.id]?.planTriggers == true &&
                online[target.device.id]?.planTriggers == true
            return target
        }
    }
}

struct PlanDraftStep: Identifiable, Sendable {
    let id = UUID().uuidString.lowercased()
    var prompt = ""
    var target: String?
    var after = Set<String>()
    var ask = false
    var waitForIdle = false
    var issue: String?

    var text: String { prompt.trimmingCharacters(in: .whitespacesAndNewlines) }
    func prerequisites(_ steps: [Self]) -> String {
        let positions = steps.indices.filter { after.contains(steps[$0].id) }.map { String($0+1) }
        return positions.isEmpty ? "无前置步骤" : "等待步骤 " + positions.joined(separator: "、")
    }

    static func validate(_ items: [Self], among targets: [PlanTarget], triggered: Bool = false) throws {
        let single = items.count == 1 && (triggered || items.first?.waitForIdle == true)
        guard single || (2...10).contains(items.count) else { throw WorkFailure(code: "plan_limit") }
        var ancestors: [String: Set<String>] = [:]
        var lastWriter: [String: String] = [:]
        for step in items {
            guard ancestors[step.id] == nil, step.after.isSubset(of: Set(ancestors.keys)),
                  !step.text.isEmpty, step.text.unicodeScalars.count <= 16_000,
                  !step.text.contains("\0") else { throw WorkFailure(code: "plan_changed") }
            guard let participant = targets.first(where: { $0.id == step.target }),
                  participant.usable(waitForIdle: step.waitForIdle)
            else { throw WorkFailure(code: "choose_agent") }
            if (single || triggered) && !participant.supportsTriggers { throw WorkFailure(code: "trigger_unavailable") }
            var parents = step.after
            for key in step.after { parents.formUnion(ancestors[key] ?? []) }
            if participant.session != nil {
                if let previous = lastWriter[participant.id], !parents.contains(previous) {
                    throw WorkFailure(code: "same_session")
                }
                lastWriter[participant.id] = step.id
            }
            ancestors[step.id] = parents
        }
    }
}

struct PlanPreview: Encodable, Sendable {
    struct Option: Encodable {
        let slot: Int
        let device, tool: String
        let project: String?
        let updated: Double
        let available: Bool
    }
    let prompt: String
    let candidates: [Option]
    init(prompt: String, targets: [PlanTarget]) {
        self.prompt = prompt
        candidates = targets.prefix(400).enumerated().map { index, t in
            Option(slot: index, device: t.device.pairingName, tool: t.tool, project: t.project,
                   updated: t.session?.updated ?? 0, available: t.available)
        }
    }
}

struct PlanSuggestion: Decodable {
    struct Step: Decodable {
        let prompt: String
        let slot: Int?
        let after: [Int]
        let issue: String?
    }
    let steps: [Step]
    let issue: String?

    func draft(among targets: [PlanTarget]) throws -> [PlanDraftStep] {
        if let issue { throw WorkFailure(code: issue) }
        guard (2...10).contains(steps.count) else { throw NodeError.reply }
        var result: [PlanDraftStep] = []
        for step in steps {
            guard step.after.allSatisfy(result.indices.contains), step.after.count <= result.count,
                  (1...6000).contains(step.prompt.unicodeScalars.count) else { throw NodeError.reply }
            var draft = PlanDraftStep(prompt: step.prompt,
                                      after: Set(step.after.map { result[$0].id }), issue: step.issue)
            if let slot = step.slot {
                guard targets.prefix(400).indices.contains(slot), targets[slot].available, step.issue == nil
                else { throw NodeError.reply }
                draft.target = targets[slot].id
            }
            result.append(draft)
        }
        return result
    }
}

struct PlanPrerequisite: Identifiable, Sendable {
    let id: String
    let title: String
    var name: String { "\(title) · \(id.prefix(8))" }
}

struct PlanRecord: Decodable, Identifiable, Sendable {
    struct Step: Decodable, Identifiable {
        let id, target, tool: String
        let project: String?
        let after: [String]
        let attempt: Int
        let state: String
        let issue, job: String?
        let seen: Double?
        let updated: Double
        let blocked: Bool
        var waitForIdle: Bool? = nil
        var waitingForIdle: Bool? = nil
        var canRetry: Bool { attempt < 3 && ["failed", "interrupted", "cancelled"].contains(state) }
        var finished: Bool { ["completed","failed","interrupted","cancelled"].contains(state) }
        func accepts(_ item: WorkItem) -> Bool {
            item.id == job && item.thread == id && item.project == project &&
                (item.action == "chat" ? tool == "OpenClaw" && item.ref == nil :
                    item.action == "resume" && tool != "OpenClaw" && item.ref != nil)
        }
    }

    let id, title, phase: String
    let created, expires: Double
    let steps: [Step]
    var startAt: Int? = nil
    var afterPlan: String? = nil
    var previousTitle: String? = nil
    var previousCompleted: Bool? = nil
    var notice: String? = nil
    var waitingForPrevious: Bool {
        phase == "linking" && afterPlan != nil && previousCompleted != true &&
            !steps.contains { $0.state == "pending" }
    }
    var waitingForTime: Bool {
        phase == "linking" && !waitingForPrevious && startAt != nil && !steps.contains { $0.state == "pending" }
    }
    var waitingForIdle: Bool {
        let ready = steps.filter { step in
            !step.finished && !step.blocked && steps.allSatisfy { !step.after.contains($0.id) || $0.state == "completed" }
        }
        return phase == "running" && !ready.isEmpty && ready.allSatisfy { $0.waitingForIdle == true }
    }
    var finished: Bool { ["completed","cancelled","expired"].contains(phase) }
    var completed: Int { steps.filter { $0.state == "completed" }.count }
    var needsAttention: Bool { !finished && steps.contains { $0.state == "waiting" || $0.canRetry } }

    func checked(_ expected: String? = nil) throws -> Self {
        if let afterPlan {
            guard canonicalUUID(afterPlan), afterPlan != id, previousCompleted != nil,
                  (1...80).contains(previousTitle?.unicodeScalars.count ?? 0) || finished
            else { throw NodeError.reply }
        }
        if let startAt, Double(startAt) <= created || Double(startAt) > expires - 300 {
            throw NodeError.reply
        }
        guard canonicalUUID(id), expected == nil || expected == id,
              notice.map(canonicalUUID) ?? true,
              (1...80).contains(title.unicodeScalars.count), (1...10).contains(steps.count),
              steps.count > 1 || startAt != nil || afterPlan != nil || steps.first?.waitForIdle == true,
              created.isFinite, expires.isFinite, expires > created,
              ["draft","linking","running","paused","attention","cancelling","cancelled",
               "completed","expired"].contains(phase) else { throw NodeError.reply }
        var known = Set<String>()
        for step in steps {
            guard canonicalUUID(step.id), !known.contains(step.id),
                  step.waitForIdle != true || (step.tool != "OpenClaw" && step.project != nil),
                  step.waitingForIdle != true || (step.waitForIdle == true && step.state == "ready"),
                  step.after.allSatisfy(known.contains), BarkLink.isHex(step.target, length: 64),
                  (1...3).contains(step.attempt), step.job.map(canonicalUUID) ?? true,
                  step.attempt != 1 || step.job == nil || step.job == step.id,
                  ["pending","ready","starting","waiting","queued","running","completed",
                   "cancelled","interrupted","failed"].contains(step.state)
            else { throw NodeError.reply }
            known.insert(step.id)
        }
        return self
    }
}

struct PlanControl: Encodable, Sendable {
    let operation: String
    var step: String? = nil
    var attempt: Int? = nil
}

extension Node {
    func plans() async throws -> [PlanRecord] {
        let records: [PlanRecord] = try await get("plans", query: [.init(name: "single", value: "true")])
        guard records.count <= 80, Set(records.map(\.id)).count == records.count else { throw NodeError.reply }
        return try records.map { try $0.checked() }
    }

    func plan(_ id: String, control: PlanControl? = nil) async throws -> PlanRecord {
        guard canonicalUUID(id) else { throw NodeError.reply }
        let record: PlanRecord
        if let control { record = try await post("plans/\(id)/control", control) }
        else { record = try await get("plans/\(id)") }
        return try record.checked(id)
    }
}
