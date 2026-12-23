import SwiftUI

struct AgentSession: Codable, Identifiable, Equatable, Sendable {
    let ref, tool, project, state: String
    let updated: Double
    let resumable: Bool
    var canWaitForIdle: Bool? = nil
    var id: String { ref }
    var label: String {
        if state == "busy" { return "工作中" }
        if state == "unknown" { return "状态未确认" }
        return resumable ? "可接续" : "只读"
    }
}

enum SessionStep: String, Sendable {
    case request, start, step, tool, result, reply, end, stopped, failed

    var label: String {
        switch self {
        case .request: "收到新消息"
        case .start: "开始新一轮"
        case .step: "开始下一步"
        case .tool: "发起工具调用"
        case .result: "收到工具返回"
        case .reply: "生成一条回复"
        case .end: "本轮结束"
        case .stopped: "本轮已停止"
        case .failed: "本轮出错"
        }
    }

    var symbol: String {
        switch self {
        case .request: "text.bubble"
        case .start, .step: "arrow.right.circle"
        case .tool: "wrench.and.screwdriver"
        case .result: "arrow.turn.down.left"
        case .reply: "bubble.left"
        case .end: "flag"
        case .stopped: "stop.circle"
        case .failed: "exclamationmark.triangle"
        }
    }

    var terminal: Bool { self == .end || self == .stopped || self == .failed }
}

struct SessionCatalog: Decodable, Sendable {
    struct AgentTool: Decodable, Identifiable {
        let name: String
        let installed: Bool
        let count: Int
        var id: String { name }
    }
    let sessions: [AgentSession]
    let tools: [AgentTool]
    // Display metadata stays local to this catalog and never travels in Routing.
    var activity: [String: [String]]? = nil

    func steps(for session: AgentSession) -> [SessionStep] {
        guard let codes = activity?[session.ref], (1...5).contains(codes.count),
              sessions.contains(session), ["idle", "busy"].contains(session.state)
        else { return [] }
        let steps = codes.compactMap(SessionStep.init(rawValue:))
        guard steps.count == codes.count, let last = steps.last,
              last.terminal == (session.state == "idle"),
              !steps.dropLast().contains(where: \.terminal),
              !steps.dropFirst().contains(where: { $0 == .request || $0 == .start })
        else { return [] }
        return steps
    }

    func hasRecentWork(at now: TimeInterval) -> Bool {
        sessions.contains { $0.state == "busy" && (-30...900).contains(now - $0.updated) }
    }
}

struct WorkItem: Decodable, Identifiable, Equatable, Sendable {
    let id, thread, prompt, action, mode, state: String
    let ref, project, result, error: String?
    let created, updated: Double
    let started: Double?
    let tokens: Int?
    var steps: [TaskStep]? = nil
    var output: String? = nil
    var omitMemory: Bool? = nil
    var publishedFiles: Bool {
        state == "completed" && action == "resume" && (output == "ready" || output == "partial")
    }
    var active: Bool { ["waiting", "queued", "running"].contains(state) }
    var title: String {
        switch state {
        case "waiting": "待确认"
        case "queued": "排队中"
        case "running": "执行中"
        case "completed": "已完成"
        case "failed": "未完成"
        case "cancelled": "已取消"
        case "interrupted": "已中断"
        default: "状态未知"
        }
    }
    var icon: String {
        switch state {
        case "waiting": "hand.raised"
        case "running": "waveform"
        case "completed": "checkmark.circle.fill"
        case "failed", "interrupted": "exclamationmark.triangle"
        case "cancelled": "xmark.circle"
        default: "clock"
        }
    }
    var tint: Color {
        switch state {
        case "waiting", "interrupted": .orange
        case "failed": .red
        case "completed": .green
        case "cancelled": .secondary
        default: .indigo
        }
    }
    var executionSeconds: Double? {
        guard !active, let started, started >= created, updated >= started,
              (updated - started).isFinite else { return nil }
        return updated - started
    }

    static func timeLabel(_ seconds: Double) -> String {
        seconds < 1 ? "不到 1 秒" : seconds.formatted(.number.precision(.fractionLength(0...1))) + " 秒"
    }

    var summary: String {
        var values: [String] = []
        if let executionSeconds { values.append(Self.timeLabel(executionSeconds)) }
        if let tokens, tokens >= 0 { values.append("\(tokens.formatted()) tokens") }
        return values.joined(separator: " · ")
    }
}

enum JobControl: String, Sendable {
    case approve, decline, cancel

    func permits(_ item: WorkItem, legacyStop: Bool = false) -> Bool {
        switch self {
        case .approve, .decline: item.state == "waiting"
        case .cancel: item.state == "queued" || item.state == "running" || (legacyStop && item.state == "waiting")
        }
    }

    func receipt(for item: WorkItem) -> String? {
        switch (self, item.state) {
        case (.approve, "queued"): "任务已排队"
        case (.approve, "running"): "任务执行中"
        case (.approve, "completed"): "任务已完成"
        case (.decline, "cancelled"), (.cancel, "cancelled"):
            item.error == nil ? "任务已取消" : nil
        default: nil
        }
    }
}

enum JobUpdate { case sending, uncertain, legacy }

extension WorkItem {
    func readable(with grants: [String]) -> Bool {
        switch action {
        case "chat": grants.contains("chat")
        case "resume": grants.contains("resume") && grants.contains("sessions")
        default: false
        }
    }

    // Full responses only. The activity feed truncates the prompt at 128 characters.
    func matches(_ original: WorkItem) -> Bool {
        id == original.id && thread == original.thread && action == original.action &&
            mode == original.mode && ref == original.ref && project == original.project &&
            created == original.created && prompt == original.prompt && omitMemory == original.omitMemory &&
            (state != "waiting" || output == original.output)
    }

    func canFollow(_ previous: WorkItem) -> Bool {
        guard id == previous.id, thread == previous.thread, action == previous.action else { return false }
        if !previous.active { return state == previous.state }
        switch state {
        case "waiting": return previous.state == "waiting"
        case "queued": return previous.state != "running"
        case "running": return previous.state != "running" || updated >= previous.updated
        default: return true
        }
    }
}

enum Autonomy: String, CaseIterable, Identifiable, Codable, Sendable {
    case autonomous, assisted, custom
    var id: String { rawValue }
    var title: String {
        switch self {
        case .autonomous: "自主模式"
        case .assisted: "辅助模式"
        case .custom: "自定义"
        }
    }
    var detail: String {
        switch self {
        case .autonomous: "已授权的对话与会话接续可直接执行。"
        case .assisted: "每次发送后先向你确认，再交给助手执行。"
        case .custom: "按设备和项目设置哪些任务需要先确认。"
        }
    }
}

struct Conversation: Codable, Hashable {
    var thread = UUID().uuidString.lowercased()
    var deviceID: String?
    var ref: String?

    func canRead(with grants: [String]) -> Bool {
        ref == nil ? grants.contains("chat") : grants.contains("sessions") && grants.contains("resume")
    }
}

// Only retry read-only requests. Sending a decision or task requires an explicit user action.
@MainActor
enum ReadRecovery {
    static func retryable(_ error: Error) -> Bool {
        switch error {
        case NodeError.offline, NodeError.cannotConnect, NodeError.timedOut: true
        case NodeError.response(let code, _): [408, 502, 503, 504].contains(code)
        default: false
        }
    }

    static func recover<Value: Sendable>(
        current: () -> Bool,
        reconnecting: (Bool) -> Void,
        pause: (Int) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
        read: () async throws -> Value
    ) async throws -> Value {
        var delay = 1
        while current() {
            try Task.checkCancellation()
            do {
                let value = try await read()
                try Task.checkCancellation()
                guard current() else { throw CancellationError() }
                if delay > 1 { reconnecting(false) }
                return value
            } catch {
                try Task.checkCancellation()
                guard current() else { throw CancellationError() }
                guard retryable(error) else { throw error }
                if delay == 1 { reconnecting(true) }
                try await pause(delay)
                delay = min(15, delay * 2)
            }
        }
        throw CancellationError()
    }
}

struct PendingTurn {
    let submission: Submission
    let client: String
    let regeneration: Bool
}

extension WorkItem {
    // Bypass natural-language routing on a second take. It must stay with the
    // original device and thread even if the most recent session has changed.
    func regenerate(in conversation: Conversation, mode: Autonomy, automaticChat: Bool) -> Submission? {
        guard state == "completed", conversation.deviceID != nil, conversation.thread == thread,
              conversation.ref == ref, !prompt.isEmpty,
              (action == "chat" && ref == nil) || (action == "resume" && ref != nil) else { return nil }
        let approval = action == "resume" || self.mode == "assisted"
        return Submission(thread: thread, prompt: prompt, ref: ref, mode: approval ? .assisted : mode,
                          automatic: automaticChat && action == "chat" && !approval ? ["chat"] : [],
                          project: project, collect: action == "resume" && output != nil, omitMemory: omitMemory == true)
    }
}

struct Submission: Encodable, Sendable {
    var id = UUID().uuidString.lowercased()
    let thread, prompt: String
    let ref: String?
    let mode: Autonomy
    let automatic: [String]
    var project: String? = nil
    var collect = false
    var omitMemory = false
    var sessionUpdated: Double? = nil
    var intent: String { ref == nil ? "chat" : "auto" }

    func encode(to encoder: Encoder) throws {
        enum Keys: String, CodingKey {
            case id, thread, prompt, ref, mode, automatic, intent, project, collect, omitMemory, sessionUpdated
        }
        var values = encoder.container(keyedBy: Keys.self)
        try values.encode(id, forKey: .id)
        try values.encode(thread, forKey: .thread)
        try values.encode(prompt, forKey: .prompt)
        try values.encodeIfPresent(ref, forKey: .ref)
        try values.encodeIfPresent(project, forKey: .project)
        if ref != nil && project != nil { try values.encodeIfPresent(sessionUpdated, forKey: .sessionUpdated) }
        try values.encode(mode, forKey: .mode)
        try values.encode(automatic, forKey: .automatic)
        try values.encode(intent, forKey: .intent)
        if collect && ref != nil { try values.encode(true, forKey: .collect) }
        if omitMemory && ref == nil { try values.encode(true, forKey: .omitMemory) }
    }
}

struct Route: Decodable {
    let action: String
    let ref, reason: String?
    var busyRef: String? = nil
}

enum MessageRoute {
    case send(Device, Conversation, AgentSession? = nil)
    case busy(LocatedSession)
}

struct Routing: Encodable {
    let prompt: String
    let sessions: [AgentSession]
}

struct LocatedSession: Identifiable {
    let device: Device
    let session: AgentSession
    var id: String { session.id }
}

struct LocatedJob: Identifiable {
    var requestRoute: RequestRoute { RequestRoute(client: device.client, kind: .job, id: item.id) }
    let device: Device
    let item: WorkItem
    var id: String { device.id + item.id }
}

struct WorkFailure: LocalizedError {
    let code: String
    var errorDescription: String? {
        switch code {
        case "ambiguous_session": "有多个最近使用的会话，请选一个继续。"
        case "ambiguous_device": "匹配到多台电脑。请写明一台电脑的名称，或从会话列表选择。"
        case "explicit_device_alias": "指令包含设备别名。请用「在设备别名上继续」明确指定电脑，或从会话列表选择。"
        case "ambiguous_project": "匹配到多个项目。请写明一个项目，或从会话列表选择。"
        case "ambiguous_tool": "指令中提到了多个 Agent。请指定一个执行，或安排多 Agent 协作。"
        case "session_conflict": "指定的电脑、项目或工具和当前会话不同。请切换会话后再发送。"
        case "session_missing": "没有找到对应的会话，请确认工作电脑在线且已授权项目目录。"
        case "project_missing": "找不到指定的项目。请核对项目名，或从会话列表选择。"
        case "session_scan_pending": "部分设备的会话还没读取成功。请稍后重试，或写明要接续的电脑。"
        case "recent_session_offline": "最近的匹配会话在离线设备上。请等它上线，或写明要接续的电脑。"
        case "session_busy", "writer_busy": "这个会话仍在执行任务，稍后再试。"
        case "read_only": "此会话目前只读。请检查工具是否可用、工作是否结束，以及设备授权。"
        case "not_granted": "当前设备没有授予此操作权限。"
        case "withdrawn_before_start": "执行权限已撤回，任务在开始前已取消。"
        case "review_missing", "review_closed": "这条请求已处理、已过期或已撤销。"
        case "review_source_changed": "请求与原任务不一致，已停止处理。请在原设备核对任务。"
        case "invalid_answer": "请核对每个问题的选项和回答，请勿提交密码或密钥。"
        case "session_changed": "电脑上的会话已经更新，请核对最新状态后再继续。"
        case "host_missing": "请先添加已开启助手对话权限的智能体主机。"
        case "host_selection": "原默认主机不可用。请在个人设置中选择默认主机。"
        case "coordinator_disabled": "需要一台已开启协作的智能体主机。请检查主机版本和对话权限。"
        case "untrusted_coordinator": "执行设备尚未登记这台协作主机。请在电脑上核对主机证书。"
        case "plan_missing": "未找到这个计划，请检查主机和配对。"
        case "plan_limit": "普通协作需要 2 至 10 步。设置触发条件后可以只安排 1 步。每个配对最多同时保留 8 个计划。"
        case "trigger_unavailable": "触发条件需要更新协作主机和参与设备。请确认设备在线并支持此功能。"
        case "prerequisite_unavailable": "前置计划已取消、已到期或尚未启动，请重新选择。"
        case "plan_changed", "id_already_used": "计划状态已变化，请先刷新并核对进度。"
        case "plan_expired": "计划已到期，或设备时间与主机不一致。"
        case "invalid_start_time": "请选择未来的开始时间，并在有效期内至少留出 5 分钟执行。"
        case "schedule_unavailable": "所选设备暂不支持预约，请核对设备是否在线并已更新。"
        case "retry_unavailable": "这一步无法再重试，请检查最新状态。"
        case "split_needed": "请用“然后”“同时”或换行分隔至少两件事，也可以手动添加步骤。"
        case "choose_agent": "请为这一步选择执行设备和 Agent。"
        case "same_session": "同一会话无法同时执行两步。请添加先后关系或更换会话。"
        case "planner_unavailable", "work_unavailable": "协作服务暂时不可用，请检查设备上的服务状态。"
        case "device_missing": "原设备当前不可用，请先检查设备连接。"
        case "file_permission_required": "任务交付需要文件和会话接续权限。请刷新设备状态后再试。"
        case "requires_session": "请选择可以接续的电脑会话。"
        case "tool_failed": "工作工具未能接续，请在电脑上核对登录状态和项目权限。"
        case "tool_protocol": "工具交互接口未能完成请求，请在电脑上确认版本和会话状态。"
        case "tool_unavailable": "设备上找不到对应的 Agent 命令。"
        case "check_before_retry": "未能确认远端操作是否结束。请先核对工作状态，再决定是否重试。"
        case "gateway_policy", "gateway_unavailable": "请在主机上检查 Workspace 助手的配置。"
        case "gateway_failed", "gateway_refused": "助手未能响应，请检查 OpenClaw 和模型服务。"
        case "preferences_changed": "助手设置已经变化，请重新核对后提交。"
        case "model_not_granted": "主机不再提供该模型，请重新选择。"
        case "profile_unavailable": "无法读取助手设置。请在主机核对存储和本地密钥。"
        case "empty_preferences": "请先填写偏好，或关闭记忆。"
        case "timeout": "响应超时，请核对远端状态后重试。"
        default: "任务未完成（\(code)）。"
        }
    }

    static func describe(_ error: Error) -> String {
        if case NodeError.response(_, let code) = error, !code.isEmpty {
            return WorkFailure(code: code).localizedDescription
        }
        return error.localizedDescription
    }
}

extension Node {
    func jobs(thread: String? = nil, before: Double? = nil) async throws -> [WorkItem] {
        var items = thread.map { [URLQueryItem(name: "thread", value: $0)] } ?? []
        if let before {
            items.append(URLQueryItem(name: "before", value: String(before)))
            items.append(URLQueryItem(name: "limit", value: "100"))
        }
        return try await get("tasks", query: items)
    }
    func job(_ id: String) async throws -> WorkItem {
        guard UUID(uuidString: id) != nil else { throw NodeError.reply }
        let item: WorkItem = try await get("tasks/\(id)")
        guard item.id == id else { throw NodeError.reply }
        return item
    }
    func submit(_ body: Submission) async throws -> WorkItem { try await post("tasks", body) }
    func control(_ action: JobControl, for item: WorkItem) async throws -> WorkItem {
        guard UUID(uuidString: item.id) != nil else { throw NodeError.reply }
        let result: WorkItem = try await post("tasks/\(item.id)/\(action.rawValue)", [String: String]())
        guard result.matches(item), result.canFollow(item) else { throw NodeError.reply }
        return result
    }
}

extension Fleet {
    func recentSteps(for work: LocatedSession) -> [SessionStep] {
        let device = work.device
        guard let status = online[device.id], status.grants.contains("sessions"),
              status.projects.contains(work.session.project),
              devices.contains(where: { $0.samePairing(as: device) && $0.grants.contains("sessions") })
        else { return [] }
        return catalogs[device.id]?.steps(for: work.session) ?? []
    }

    var sessions: [LocatedSession] {
        devices.flatMap { device in
            (catalogs[device.id]?.sessions ?? []).map { LocatedSession(device: device, session: $0) }
        }.sorted { $0.session.updated > $1.session.updated }
    }
    var jobs: [LocatedJob] {
        devices.flatMap { device in
            (history[device.id] ?? []).map { LocatedJob(device: device, item: $0) }
        }.sorted { $0.item.updated > $1.item.updated }
    }

    func open(_ job: LocatedJob) {
        request = nil
        conversation = Conversation(thread: job.item.thread, deviceID: job.device.id, ref: job.item.ref)
        selection = 0
    }

    func open(_ work: LocatedSession) {
        request = nil
        conversation = Conversation(deviceID: work.device.id, ref: work.session.ref)
        selection = 0
    }

    var recentHandoff: LocatedSession? {
        // Apply the same recency and permission checks as an unqualified "继续".
        guard let scope = try? selection(for: "继续"), let first = scope.choices.first else { return nil }
        return try? scope.target(for: first.id, current: sessions, online: Set(online.keys))
    }

    private func selection(for prompt: String, pinned: LocatedSession? = nil) throws -> SessionSelection {
        let known = online.filter { $0.value.grants.contains("sessions") }.mapValues(\.projects)
        let scope = SessionSelection(prompt, devices: devices, sessions: sessions, online: Set(online.keys),
                                     projects: known, pinned: pinned,
                                     unscanned: Set(devices.filter { catalogs[$0.id] == nil }.map(\.id)),
                                     defaultHost: host?.client)
        if let issue = scope.issue { throw WorkFailure(code: issue) }
        return scope
    }

    func route(_ prompt: String, from previous: Conversation) async throws -> MessageRoute {
        let continuing = SessionSelection.isContinuation(prompt)
        if let id = previous.deviceID {
            guard let device = devices.first(where: { $0.id == id }) else { throw WorkFailure(code: "device_missing") }
            if let ref = previous.ref {
                guard online[id] != nil else { throw WorkFailure(code: "device_missing") }
                guard previous.canRead(with: device.grants) else { throw WorkFailure(code: "read_only") }
                try await refreshForHandoff([device])
                guard let pinned = sessions.first(where: { $0.device.client == device.client && $0.id == ref })
                else { throw WorkFailure(code: "session_missing") }
                if continuing { _ = try selection(for: prompt, pinned: pinned) }
                if pinned.session.state == "busy" {
                    guard pinned.session.canWaitForIdle == true else { throw WorkFailure(code: "session_busy") }
                    return .busy(pinned)
                }
                guard pinned.session.state == "idle", pinned.session.resumable else { throw WorkFailure(code: "read_only") }
                return .send(pinned.device, previous, pinned.session)
            }
            if !continuing {
                guard previous.canRead(with: device.grants) else { throw WorkFailure(code: "read_only") }
                return .send(device, previous)
            }
        }
        if !continuing {
            guard let host else { throw WorkFailure(code: hosts.isEmpty ? "host_missing" : "host_selection") }
            return .send(host, Conversation(thread: previous.thread, deviceID: host.id))
        }
        let chosen = host?.client
        if chosen == nil, SessionSelection.requestsHost(prompt) { throw WorkFailure(code: "host_selection") }
        let targets = SessionSelection.destinations(in: prompt, devices: devices, defaultHost: chosen)
        if let issue = SessionSelection.destinationIssue(in: prompt, devices: devices, targets: targets) {
            throw WorkFailure(code: issue)
        }
        try await refreshForHandoff(targets.isEmpty ? devices : targets)
        guard host?.client == chosen else { throw WorkFailure(code: "session_changed") }
        let scope = try selection(for: prompt)
        guard let first = scope.choices.first else { throw WorkFailure(code: "session_missing") }
        let coordinator: Device
        if scope.choices.contains(where: { $0.device.client != first.device.client }) {
            guard let host, online[host.id] != nil else { throw WorkFailure(code: "ambiguous_device") }
            coordinator = host
        } else {
            coordinator = first.device
        }
        let route: Route = try await Node(coordinator).post("route",
            Routing(prompt: scope.prompt, sessions: scope.choices.map(\.session)))
        try Task.checkCancellation()
        let latest = try selection(for: prompt)
        guard host?.client == chosen,
              devices.contains(where: { $0.client == coordinator.client && $0.address == coordinator.address }),
              online[coordinator.id] != nil else { throw WorkFailure(code: "session_changed") }
        if route.action == "blocked", route.reason == "session_busy", route.ref == nil, let ref = route.busyRef {
            let planned = try scope.busyTarget(for: ref, current: sessions, online: Set(online.keys))
            let target = try latest.busyTarget(for: ref, current: sessions, online: Set(online.keys))
            guard target.matchesSource(planned) else { throw WorkFailure(code: "session_changed") }
            return .busy(target)
        }
        if route.action == "resume", route.busyRef == nil, let ref = route.ref {
            let planned = try scope.target(for: ref, current: sessions, online: Set(online.keys))
            let target = try latest.target(for: ref, current: sessions, online: Set(online.keys))
            guard target.matchesSource(planned) else { throw WorkFailure(code: "session_changed") }
            return .send(target.device, Conversation(deviceID: target.device.id, ref: ref), target.session)
        }
        throw WorkFailure(code: route.reason ?? "session_missing")
    }
}
