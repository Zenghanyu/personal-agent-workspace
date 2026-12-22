import SwiftUI

extension PlanRecord.Step {
    var tint: Color {
        if blocked || state == "waiting" { return .orange }
        if state == "completed" { return .green }
        if ["failed","interrupted"].contains(state) { return .red }
        return .secondary
    }
}

struct PlanDetails: View {
    @EnvironmentObject private var fleet: Fleet
    @Environment(\.scenePhase) private var phase
    let host: Device
    @State var plan: PlanRecord
    @State private var results = PlanResults()
    @State private var showingReport = false
    @State private var error: String?
    @State private var commandError: String?
    @State private var confirmCancel = false
    @State private var retry: PlanRecord.Step?
    @State private var working = false
    @State private var generation = 0

    private var online: Bool { fleet.planBrowserCoordinator?.client == host.client }
    private var visible: Bool { phase == .active && fleet.selection == 3 && online }
    private var visibleNotice: String? {
        guard visible, let bark = fleet.online[host.id]?.bark, bark.active,
              bark.plans?.includes(plan.phase) == true else { return nil }
        return plan.notice
    }
    private var liveTargets: Set<String> {
        guard visible else { return [] }
        return Set(plan.steps.compactMap { step in
            guard let target = device(for: step), fleet.online[target.id] != nil else { return nil }
            return target.client
        }).union([host.client])
    }
    private var canManage: Bool { online && !plan.finished && !working && plan.phase != "cancelling" }

    var body: some View {
        List {
            Section {
                PlanProgress(plan: plan)
                if fleet.chatHosts.count > 1 || fleet.host?.client != host.client {
                    LabeledContent("协作主机", value: host.name).font(.subheadline)
                }
                if !online {
                    Label("主机离线，显示上次进度。", systemImage: "wifi.slash").foregroundStyle(.secondary)
                } else if let error {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                controls
            } footer: { Text(statusNote) }
            Section("步骤与结果") {
                ForEach(Array(plan.steps.enumerated()), id: \.element.id) { index, step in
                    stepRow(index, step)
                }
            }
        }.navigationTitle("协作详情").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("汇总") { showingReport = true }
                        .accessibilityIdentifier("planReport")
                }
            }
            .sheet(isPresented: $showingReport) {
                PlanReportPage(host: host, plan: $plan, results: $results, reload: update) { job in
                    showingReport = false
                    open(job)
                }
            }
            .refreshable { await update() }
            .task(id: visibleNotice) {
                guard let occurrence = visibleNotice else { return }
                let seen = RequestRoute(client: host.client, kind: .plan, id: occurrence)
                try? await Node(host).markVisible([seen])
            }
            .task(id: liveTargets) {
                results.retain(plan, devices: fleet.planParticipants.filter { liveTargets.contains($0.client) })
                guard visible else { return }
                var remaining = 3
                while !Task.isCancelled {
                    await update()
                    if plan.finished {
                        // A final board update and the last task body travel over different connections.
                        let missing = plan.steps.contains { step in
                            guard step.job != nil, let source = device(for: step),
                                  liveTargets.contains(source.client) else { return false }
                            return results.item(for: step, on: source)?.active != false
                        }
                        guard remaining > 0, missing else { return }
                        remaining -= 1
                    }
                    do { try await Task.sleep(for: .seconds(3)) } catch { return }
                }
            }
            .confirmationDialog("取消整个计划？", isPresented: $confirmCancel, titleVisibility: .visible) {
                Button("取消整个计划", role: .destructive) { send(PlanControl(operation: "cancel")) }
            } message: {
                Text("将阻止未启动的步骤并请求停止正在运行的任务。离线设备可能延后收到，已发生的操作无法撤销。")
            }
            .confirmationDialog("重新执行这一步？", isPresented: Binding(get: { retry != nil },
                                set: { if !$0 { retry = nil } }), titleVisibility: .visible, presenting: retry) { step in
                Button("申请重试") { send(PlanControl(operation: "retry", step: step.id, attempt: step.attempt)) }
            } message: { step in
                Text("请先核对 \(step.project ?? step.tool) 的执行结果，避免重复操作。重试将使用原指令，执行前会再次请你确认。")
            }
            .alert("未能确认操作结果", isPresented: Binding(get: { commandError != nil },
                      set: { if !$0 { commandError = nil } })) {
                Button("知道了") { commandError = nil }
            } message: { Text(commandError ?? "") }
    }

    private var statusNote: String {
        switch plan.phase {
        case "draft": "还没有启动。未能完成登记的计划会在 30 分钟后过期。"
        case "linking" where plan.waitingForPrevious: "前置计划成功后才会执行。它取消或到期时，本计划也会取消。"
        case "running" where plan.waitingForIdle: "正在等待指定会话空闲。手机可以离线，设备会在执行前再次检查权限。"
        case "linking": plan.waitingForTime ? "登记已完成。主机和执行设备都会检查预约时间，手机可以离线。"
            : "等待所有执行设备首次联系 \(host.name)。未完成登记的计划会在 30 分钟后过期。"
        case "paused": "暂不启动后续步骤。已经放行的任务仍可继续。"
        case "attention": "部分步骤未能完成。核对原设备状态后，可单独重试。"
        case "cancelling": "正在等待执行设备确认取消。离线设备可能延后收到。"
        case "expired": "主机已停止放行后续步骤。请到原设备确认最后执行状态。"
        case "cancelled": "已停止派发任务，取消前发生的操作不会回滚。"
        case "completed": "下方结果由手机从对应设备读取。点开步骤查看完整回答和成品。"
        default: "由 \(host.name) 协调。暂停会阻止后续步骤启动。"
        }
    }

    @ViewBuilder private var controls: some View {
        if !plan.finished && plan.phase != "cancelling" {
            HStack {
                if plan.phase == "paused" {
                    Button("继续计划", systemImage: "play.fill") { send(.init(operation: "resume")) }
                        .accessibilityIdentifier("resumePlan")
                } else if plan.phase != "draft" {
                    Button("暂停计划", systemImage: "pause.fill") { send(.init(operation: "pause")) }
                        .accessibilityIdentifier("pausePlan")
                }
                Spacer()
                if working { ProgressView() }
                Spacer()
                Button("取消计划", systemImage: "xmark.circle", role: .destructive) { confirmCancel = true }
                    .accessibilityIdentifier("cancelPlan")
            }.buttonStyle(.borderless).disabled(!canManage)
        }
    }

    private func device(for step: PlanRecord.Step) -> Device? {
        fleet.planParticipants.first(where: step.permits)
    }

    @ViewBuilder private func stepRow(_ index: Int, _ step: PlanRecord.Step) -> some View {
        let device = device(for: step)
        let connected = device.map { fleet.online[$0.id] != nil } ?? false
        let shown = connected && online ? device.flatMap { results.item(for: step, on: $0) } : nil
        let review = fleet.pendingReviews.first {
            step.job != nil && $0.device.client == device?.client && $0.review.job == step.job
        }
        let parents = plan.steps.indices.filter { step.after.contains(plan.steps[$0].id) }.map { String($0+1) }
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                StepNumber(index: index)
                VStack(alignment: .leading, spacing: 3) {
                    Text([device?.name ?? "原配对不可用", step.project].compactMap { $0 }.joined(separator: " · "))
                        .font(.subheadline.weight(.semibold))
                    Text([step.tool, step.attempt > 1 ? "第 \(step.attempt) 次" : nil].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 6)
                Text(review?.review.caption ?? plan.status(for: step)).foregroundStyle(review?.review.tint ?? step.tint)
                    .font(.caption.weight(.medium)).accessibilityIdentifier("stepState\(index)")
            }
            if step.waitForIdle == true {
                Text("仅在指定会话空闲时执行").font(.caption).foregroundStyle(.secondary)
            }
            if !parents.isEmpty {
                Text("依赖步骤 " + parents.joined(separator: "、")).font(.caption).foregroundStyle(.secondary)
            }
            if let item = shown {
                Text(item.prompt).lineLimit(3).font(.callout)
                if let result = item.result, !result.isEmpty {
                    Text(result).font(.subheadline).foregroundStyle(.secondary).lineLimit(4)
                        .accessibilityIdentifier("stepOutput\(index)")
                }
                if !item.summary.isEmpty { Text(item.summary).font(.caption2).foregroundStyle(.secondary) }
            }
            if let issue = step.issue ?? shown?.error {
                Text(WorkFailure(code: issue).localizedDescription).font(.callout).foregroundStyle(.orange)
            }
            if let device, !connected {
                Label("\(device.name) 离线", systemImage: "wifi.slash").font(.caption).foregroundStyle(.secondary)
            } else if !step.finished, !plan.finished, let seen = step.seen,
                      Date.now.timeIntervalSince1970 - seen > 30 {
                Label("设备与协作主机的连接中断，等待更新。", systemImage: "clock")
                    .font(.caption).foregroundStyle(.orange)
            } else if step.job != nil && shown == nil && device != nil {
                Text("等待设备返回结果，稍后可下拉刷新。").font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                if let device, let item = shown {
                    Button(review != nil || item.state == "waiting" ? "到助手处理" : "查看任务") {
                        open(LocatedJob(device: device, item: item))
                    }.disabled(!connected).accessibilityIdentifier("openStep\(index)")
                }
                Spacer()
                if step.canRetry && !plan.finished && ["running","paused","attention"].contains(plan.phase) {
                    Button("重试这一步") { retry = step }.disabled(!canManage || !connected)
                        .accessibilityIdentifier("retryStep\(index)")
                }
            }.font(.subheadline).buttonStyle(.borderless)
        }.padding(.vertical, 5)
    }

    private func open(_ job: LocatedJob) {
        let client = job.device.client
        guard online, fleet.online[job.device.id]?.grants.contains(job.item.action) == true,
              fleet.devices.contains(where: { $0.client == client && $0.grants.contains(job.item.action) }) else { return }
        fleet.record(job.item, on: job.device)
        fleet.open(job)
        if let review = fleet.pendingReviews.first(where: { $0.device.client == client && $0.review.job == job.item.id }) {
            fleet.request = RequestRoute(client: client, kind: .review, id: review.review.id)
        } else if job.item.state == "waiting" {
            fleet.request = RequestRoute(client: client, kind: .job, id: job.item.id)
        }
    }

    private func send(_ command: PlanControl) {
        guard canManage else { return }
        working = true
        generation += 1
        Task { @MainActor in
            defer { working = false }
            do {
                let latest = try await Node(host).plan(plan.id, control: command)
                guard online else { return }
                plan = latest
                error = nil
            } catch {
                commandError = WorkFailure.describe(error) + " 请刷新核对后再操作。"
            }
        }
    }

    @MainActor private func update() async {
        guard online, !working else { return }
        generation += 1
        let ticket = generation
        do {
            let record = try await Node(host).plan(plan.id)
            guard ticket == generation, !Task.isCancelled, online else { return }
            plan = record
            error = nil
            results.retain(record, devices: fleet.planParticipants.filter { liveTargets.contains($0.client) })
            var reads: [(Device, PlanRecord.Step, String)] = []
            for step in record.steps {
                guard let participant = device(for: step), let id = step.job,
                      fleet.online[participant.id] != nil,
                      results.item(for: step, on: participant)?.active != false else { continue }
                reads.append((participant, step, id))
            }
            await withTaskGroup(of: (Device, PlanRecord.Step, WorkItem)?.self) { group in
                for (device, step, id) in reads {
                    group.addTask {
                        guard let job = try? await Node(device).job(id), step.accepts(job) else { return nil }
                        return (device, step, job)
                    }
                }
                for await item in group {
                    guard let (source, step, job) = item, ticket == generation, !Task.isCancelled,
                          visible, liveTargets.contains(source.client),
                          device(for: step)?.client == source.client else { continue }
                    results.record(job, for: step, on: source)
                }
            }
        } catch {
            if ticket == generation && !Task.isCancelled { self.error = WorkFailure.describe(error) }
        }
    }
}
