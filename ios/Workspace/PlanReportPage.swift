import SwiftUI

extension Fleet {
    var planParticipants: [Device] {
        devices.map { device in
            guard let status = online[device.id] else { return device }
            var participant = device
            participant.grants = device.grants.filter { status.grants.contains($0) }
            return participant
        }
    }
}

struct PlanReportPage: View {
    @EnvironmentObject private var fleet: Fleet
    @Environment(\.dismiss) private var dismiss
    @AppStorage("mode") private var mode: Autonomy = .autonomous
    @AppStorage("automaticChat") private var automaticChat = true
    let host: Device
    @Binding var plan: PlanRecord
    @Binding var results: PlanResults
    let reload: () async -> Void
    let open: (LocatedJob) -> Void
    @State private var preview: PlanDiagnosis?
    @State private var expanded = Set<String>()

    private var online: Bool { fleet.planBrowserCoordinator?.client == host.client }
    private var report: PlanReport {
        let participants = fleet.planParticipants
        let connected = participants.filter { fleet.online[$0.id] != nil }.map(\.client)
        return PlanReport(plan: plan, devices: participants, connected: online ? Set(connected) : [], results: results)
    }

    var body: some View {
        let snapshot = report
        NavigationStack {
            List {
                Section {
                    PlanProgress(plan: plan)
                    if !online {
                        Label("主机离线，暂时只显示上次进度。", systemImage: "wifi.slash").foregroundStyle(.orange)
                    }
                    LabeledContent("已核对任务", value: "\(snapshot.received) / \(snapshot.expected)")
                        .accessibilityIdentifier("reportCoverage")
                    if let tokens = snapshot.tokens {
                        LabeledContent("已报告用量", value: "\(tokens.formatted()) tokens · \(snapshot.reported) 项")
                            .accessibilityIdentifier("reportedTokens")
                    } else if snapshot.expected > 0 {
                        LabeledContent("已报告用量", value: "暂无数据")
                    }
                    let durations = snapshot.durations
                    let total = durations.reduce(0, +)
                    if !durations.isEmpty && total.isFinite {
                        LabeledContent("累计执行", value: "\(WorkItem.timeLabel(total)) · \(durations.count) 项")
                    }
                } footer: {
                    Text("仅统计各步本次尝试。并行任务的执行时间相加，缺失的记录不计入。")
                }
                if !plan.finished && snapshot.rows.contains(where: { $0.action != nil }) {
                    Section("需要处理") {
                        ForEach(snapshot.rows) { row in
                            if let action = row.action {
                                Text("步骤 \(row.index + 1) · \(action)")
                                    .accessibilityIdentifier("reportIssue\(row.index)")
                            }
                        }
                        if snapshot.blocked > 0 {
                            Text("另有 \(snapshot.blocked) 步在等待前置步骤成功。").foregroundStyle(.secondary)
                        }
                    }
                }
                if online && fleet.online[host.id]?.assistantSettings == true {
                    Button("请助手分析进度", systemImage: "bubble.left.and.text.bubble.right") {
                        let policy = fleet.approval(for: host, action: "chat", mode: mode, fallback: automaticChat)
                        preview = PlanDiagnosis(plan: plan, approval: policy)
                    }.accessibilityIdentifier("reviewPlanDiagnosis")
                }
                Section {
                    ForEach(snapshot.rows) { row in
                        outcome(row)
                    }
                } header: { Text("各步结果与成品") } footer: {
                    Text("结果由手机从原设备读取。下拉可重新核对。")
                }
            }
            .refreshable { await reload() }
            .navigationTitle("协作汇总").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) {
                Button("关闭") { dismiss() }.accessibilityIdentifier("dismissReport")
            } }
            .sheet(item: $preview) { diagnosis in
                PlanDiagnosisPreview(host: host, diagnosis: diagnosis) { job in
                    preview = nil
                    open(job)
                }
            }
        }
    }

    @ViewBuilder private func outcome(_ row: PlanReport.Row) -> some View {
        let step = row.step
        let question = fleet.pendingReviews.first {
            row.item != nil && $0.device.client == row.device?.client && $0.review.job == row.item?.id
        }?.review
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                StepNumber(index: row.index)
                VStack(alignment: .leading, spacing: 3) {
                    Text(row.device?.name ?? "原配对不可用").font(.headline)
                    Text([step.project, step.tool].compactMap { $0 }.joined(separator: " · "))
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Text(question?.caption ?? plan.status(for: step)).font(.caption.weight(.medium))
                    .foregroundStyle(question?.tint ?? step.tint)
                    .accessibilityIdentifier("reportState\(row.index)")
            }
            if let job = row.item, let device = row.device {
                if let content = job.result, !content.isEmpty {
                    let full = expanded.contains(job.id)
                    let collapsible = content.count > 100 || content.prefix(100).filter({ $0.isNewline }).count >= 5
                    Text(content).lineLimit(full || !collapsible ? nil : 5).textSelection(.enabled)
                        .accessibilityIdentifier("reportAnswer\(row.index)")
                    if collapsible {
                        Button(full ? "收起" : "展开回答") {
                            if !expanded.insert(job.id).inserted { expanded.remove(job.id) }
                        }.buttonStyle(.borderless)
                    }
                }
                if !job.summary.isEmpty { Text(job.summary).font(.caption).foregroundStyle(.secondary) }
                ReplyExportButton(job: LocatedJob(device: device, item: job))
                if fleet.supportsTaskFiles(on: device) {
                    TaskDeliveries(item: job, device: device, tool: step.tool).id(job.id)
                }
                Button(question != nil ? "到助手处理" : (job.state == "waiting" ? "到助手确认" : "查看任务")) {
                    open(LocatedJob(device: device, item: job))
                }.buttonStyle(.borderless).accessibilityIdentifier("openReportStep\(row.index)")
            } else if step.job != nil {
                Text(row.device == nil ? "请核对原配对和任务权限。" :
                     (!row.online ? "连接恢复后核对结果。" : "尚未收到任务记录。"))
                    .font(.footnote).foregroundStyle(.secondary)
                    .accessibilityIdentifier("reportMissing\(row.index)")
            }
        }.padding(.vertical, 5)
    }
}

private struct PlanDiagnosisPreview: View {
    @EnvironmentObject private var fleet: Fleet
    @Environment(\.dismiss) private var dismiss
    @AppStorage("mode") private var mode: Autonomy = .autonomous
    @AppStorage("automaticChat") private var automaticChat = true
    let host: Device
    let diagnosis: PlanDiagnosis
    let finish: (LocatedJob) -> Void
    @State private var sending = false
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(diagnosis.request.prompt).lineSpacing(5).accessibilityIdentifier("planDiagnosisText")
                } header: { Text("发给 \(host.name) 上的助手") } footer: {
                    Text("新建对话，仅发送上方文字，不附带偏好笔记、任务原文、回答或文件。")
                }
                if let failure { Text(failure).foregroundStyle(.orange) }
                Button(diagnosis.approval.asks ? "发送并等待确认" : "发送给助手") {
                    Task { await send() }
                }.disabled(sending).accessibilityIdentifier("sendPlanDiagnosis")
            }
            .navigationTitle("核对分析内容").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) {
                Button("取消") { dismiss() }.disabled(sending)
            } }
            .interactiveDismissDisabled(sending)
        }
    }

    private var allowed: Bool {
        guard let status = fleet.online[host.id] else { return false }
        return fleet.planBrowserCoordinator?.client == host.client && status.grants.contains("chat") &&
            status.assistantSettings == true
    }

    private func send() async {
        guard !sending else { return }
        sending = true
        defer { sending = false }
        do {
            guard allowed else { throw NodeError.forbidden }
            let node = try Node(host)
            let status = try await node.status()
            guard status.id == host.id, status.planHost == true, status.assistantSettings == true,
                  status.grants.contains("chat") else { throw NodeError.forbidden }
            let current = try await node.plan(diagnosis.plan.id)
            let policy = fleet.approval(for: host, action: "chat", mode: mode, fallback: automaticChat)
            guard allowed, diagnosis.matches(current, approval: policy) else {
                failure = "计划或执行规则已变化，请返回汇总重新核对。"
                return
            }
            let request = diagnosis.request
            let job = try await node.submit(request)
            guard allowed, job.action == "chat", job.thread == request.thread, job.id == request.id,
                  job.ref == nil else { throw NodeError.reply }
            finish(LocatedJob(device: host, item: job))
        } catch {
            failure = WorkFailure.describe(error)
        }
    }
}
