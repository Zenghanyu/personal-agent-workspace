import Foundation

// Keep full task bodies only in the open detail view, scoped to the current attempt.
struct PlanResults {
    private struct Entry {
        let target: String
        let attempt: Int
        let item: WorkItem
    }
    private var entries: [String: Entry] = [:]

    mutating func record(_ item: WorkItem, for step: PlanRecord.Step, on device: Device) {
        guard step.permits(device), step.accepts(item) else { return }
        entries[step.id] = Entry(target: step.target, attempt: step.attempt, item: item)
    }

    func item(for step: PlanRecord.Step, on device: Device) -> WorkItem? {
        guard step.permits(device), let entry = entries[step.id], entry.target == step.target,
              entry.attempt == step.attempt, step.accepts(entry.item) else { return nil }
        return entry.item
    }

    mutating func retain(_ plan: PlanRecord, devices: [Device]) {
        entries = entries.filter { key, entry in
            guard let step = plan.steps.first(where: { $0.id == key }) else { return false }
            return step.target == entry.target && step.attempt == entry.attempt &&
                step.accepts(entry.item) && devices.contains(where: step.permits)
        }
    }
}

extension PlanRecord.Step {
    func permits(_ device: Device) -> Bool {
        guard device.planIdentity == target else { return false }
        return tool == "OpenClaw" ? device.grants.contains("chat") :
            device.grants.contains("sessions") && device.grants.contains("resume")
    }

    // Only fixed phrases may enter the diagnostic request. Never fall back to the raw code.
    var explanation: String? {
        switch issue {
        case "session_changed", "session_missing": "原会话缺失或已变化，请先核对项目和会话。"
        case "session_busy", "writer_busy": "会话正在使用中，请等当前回合结束。"
        case "not_granted", "file_permission_required", "read_only": "请在执行设备核对当前配对和项目授权。"
        case "gateway_policy", "gateway_failed", "gateway_refused", "gateway_unavailable", "model_not_granted":
            "请检查助手主机上的模型设置和服务状态。"
        case "tool_failed", "tool_unavailable", "tool_protocol": "请在执行设备核对工具安装、版本和登录状态。"
        case "timeout", "check_before_retry": "执行结果未知，重试前请检查原设备上的操作是否已完成。"
        case "preferences_changed": "助手偏好已变化，请重新核对任务。"
        case "planner_unavailable", "device_missing", "work_unavailable": "请检查执行设备是否在线、服务是否可用。"
        default: nil
        }
    }

    var reportStatus: String {
        if blocked { return "前置步骤未完成" }
        if waitingForIdle == true { return "等待会话空闲" }
        return switch state {
        case "pending": "等待连接"
        case "ready": after.isEmpty ? "等待调度" : "等待前置步骤"
        case "starting": "正在启动"
        case "waiting": "需要确认"
        case "queued": "排队中"
        case "running": "执行中"
        case "completed": "已完成"
        case "failed": "失败"
        case "interrupted": "已中断"
        case "cancelled": "已取消"
        default: "待更新"
        }
    }
}

extension PlanRecord {
    func status(for step: Step) -> String {
        if step.state == "ready" && !step.blocked {
            if waitingForPrevious { return "等待前置计划" }
            if waitingForTime { return "等待预约时间" }
            if phase == "paused" { return "计划已暂停" }
            if phase == "linking" { return "等待设备连接" }
            if !steps.allSatisfy({ !step.after.contains($0.id) || $0.state == "completed" }) {
                return "等待前置步骤"
            }
            return step.waitingForIdle == true ? "等待会话空闲" : "等待调度"
        }
        if phase == "expired" && !step.finished { return "到期前" + step.reportStatus }
        return step.reportStatus
    }
}

struct PlanReport {
    struct Row: Identifiable {
        let index: Int
        let step: PlanRecord.Step
        let device: Device?
        let online: Bool
        let item: WorkItem?
        var id: String { step.id }

        var action: String? {
            if step.blocked { return nil }
            if step.state == "waiting" { return "到助手查看并确认本次操作。" }
            guard ["failed", "interrupted", "cancelled"].contains(step.state) else { return nil }
            return step.explanation ?? "先到原设备核对最后的执行结果，避免重复操作。"
        }
    }

    let rows: [Row]

    init(plan: PlanRecord, devices: [Device], connected: Set<String>, results: PlanResults) {
        rows = plan.steps.enumerated().map { index, step in
            let device = devices.first(where: step.permits)
            let online = device.map { connected.contains($0.client) } ?? false
            let item = online ? device.flatMap { results.item(for: step, on: $0) } : nil
            return Row(index: index, step: step, device: device, online: online, item: item)
        }
    }

    var expected: Int { rows.filter { $0.step.job != nil }.count }
    var received: Int { rows.filter { $0.item != nil }.count }
    var blocked: Int { rows.filter { $0.step.blocked }.count }
    var reported: Int { rows.filter { ($0.item?.tokens ?? -1) >= 0 }.count }

    var tokens: Int? {
        let counts = rows.compactMap { $0.item?.tokens }.filter { $0 >= 0 }
        guard !counts.isEmpty else { return nil }
        var sum = 0
        for count in counts {
            let addition = sum.addingReportingOverflow(count)
            guard !addition.overflow else { return nil }
            sum = addition.partialValue
        }
        return sum
    }

    // Sum execution time only for measured jobs, never imply this is elapsed wall time.
    var durations: [Double] {
        rows.compactMap { $0.item?.executionSeconds }
    }
}

// A separate conversation for reasoning about the dependency graph. The input comes
// solely from the coordinator's board, never from file catalogs or task responses.
struct PlanDiagnosis: Identifiable {
    let id = UUID()
    let plan: PlanRecord
    let approval: ApprovalPlan
    let request: Submission

    init(plan: PlanRecord, approval: ApprovalPlan) {
        self.plan = plan
        self.approval = approval
        request = Submission(thread: UUID().uuidString.lowercased(), prompt: Self.prompt(plan), ref: nil,
                             mode: approval.mode, automatic: approval.automatic, omitMemory: true)
    }

    private static func prompt(_ plan: PlanRecord) -> String {
        var lines = ["请根据以下协作状态，按步骤编号解释进展、受阻原因和安全的下一步。只给建议，不调用工具、不执行或重试任务。没有证据时说明未知。",
                     "计划\(plan.label)，共 \(plan.steps.count) 步，已完成 \(plan.completed) 步。"]
        for (index, step) in plan.steps.enumerated() {
            let parents = plan.steps.indices.filter { step.after.contains(plan.steps[$0].id) }
            var text = "步骤 \(index + 1) · 第 \(step.attempt) 次 · \(plan.status(for: step))"
            if !parents.isEmpty { text += " · 依赖步骤 " + parents.map { String($0+1) }.joined(separator: "、") }
            if let explanation = step.explanation { text += " · " + explanation }
            lines.append(text)
        }
        return lines.joined(separator: "\n")
    }

    func matches(_ current: PlanRecord, approval: ApprovalPlan) -> Bool {
        guard self.approval == approval, current.id == plan.id, current.phase == plan.phase,
              current.steps.count == plan.steps.count, current.afterPlan == plan.afterPlan,
              current.previousCompleted == plan.previousCompleted, current.startAt == plan.startAt,
              current.expires == plan.expires, request.prompt == Self.prompt(current) else { return false }
        return zip(current.steps, plan.steps).allSatisfy { latest, original in
            latest.id == original.id && latest.target == original.target && latest.attempt == original.attempt &&
                latest.job == original.job && latest.state == original.state && latest.issue == original.issue &&
                latest.project == original.project && latest.tool == original.tool && latest.after == original.after
        }
    }
}
