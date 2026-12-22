import SwiftUI

struct PlanEditor: View {
    @EnvironmentObject private var fleet: Fleet
    @Environment(\.dismiss) private var dismiss
    @AppStorage("mode") private var mode: Autonomy = .autonomous
    @AppStorage("automaticChat") private var automaticChat = true
    @AppStorage("automaticResume") private var automaticResume = false
    @AppStorage("workspace.collectTaskFiles") private var receivesFiles = true
    let host: Device
    let askAll: Bool
    let submitted: (Bool) -> Void
    @State private var prompt: String
    @State private var title = ""
    @State private var hours = 6
    @State private var scheduled = false
    @State private var previous: PlanPrerequisite?
    @State private var selectingPrevious = false
    @State private var scheduledTime = Date.now.addingTimeInterval(15 * 60)
    @State private var omitMemory = false
    @State private var steps = [PlanDraftStep]()
    @State private var editing: PlanDraftStep?
    @State private var review: PlanLaunch?
    @State private var resolving = false
    @State private var confirmReplace = false
    @State private var issue: String?
    @FocusState private var typing: Bool

    init(host: Device, prompt: String = "", askAll: Bool = false, submitted: @escaping (Bool) -> Void = { _ in }) {
        self.host = host
        self.askAll = askAll
        self.submitted = submitted
        _prompt = State(initialValue: prompt)
    }

    private var targets: [PlanTarget] { fleet.planTargets(on: host) }
    private var descriptionText: String { prompt.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var online: Bool { fleet.coordinator?.client == host.client }
    private var enoughSteps: Bool {
        steps.count > 1 || (steps.count == 1 && (scheduled || previous != nil || steps.first?.waitForIdle == true))
    }
    private var canSchedule: Bool {
        fleet.online[host.id]?.planScheduling == true && steps.allSatisfy { step in
            guard let target = targets.first(where: { $0.id == step.target }) else { return false }
            return fleet.online[target.device.id]?.planScheduling == true
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                if !online {
                    Label("主机暂时离线，已保留当前编辑内容。", systemImage: "wifi.slash")
                        .foregroundStyle(.orange)
                }
                descriptionSection
                stepsSection
                options
            }
            .disabled(resolving)
            .scrollDismissesKeyboard(.immediately)
            .navigationTitle("新建协作")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("核对计划") { prepare() }
                        .accessibilityIdentifier("reviewPlan")
                        .disabled(!online || !enoughSteps || resolving)
                }
            }
            .refreshable { await fleet.refresh(waitForFiles: false) }
            .alert("请核对计划", isPresented: Binding(get: { issue != nil },
                                                 set: { if !$0 { issue = nil } })) {
                Button("知道了") { issue = nil }
            } message: { Text(issue ?? "") }
            .confirmationDialog("拆分后将替换下面已编辑的步骤", isPresented: $confirmReplace, titleVisibility: .visible) {
                Button("替换步骤", role: .destructive) { preview() }
            }
            .sheet(isPresented: $selectingPrevious) {
                PreviousPlanPicker(host: host, selected: $previous)
            }
            .sheet(item: $editing) { step in
                let prior = Array(steps.prefix { $0.id != step.id })
                StepEditor(step: step, previous: prior, targets: targets, forceAsk: askAll || mode == .assisted) { item in
                    if let i = steps.firstIndex(where: { $0.id == item.id }) { steps[i] = item }
                    else if steps.count < 10 { steps.append(item) }
                    issue = nil
                }
            }
            .sheet(item: $review) { plan in
                PlanReview(plan: plan, stillAllowed: { check(plan) }) { result in
                    review = nil
                    var uncertain = false
                    if case .uncertain = result { uncertain = true }
                    submitted(!uncertain)
                    dismiss()
                    fleet.showPlan(on: host, id: plan.id, uncertain: uncertain)
                }
            }
        }
    }

    private var descriptionSection: some View {
        Section {
            TextField("例如，OMP 检查接口，同时 Codex CLI 跑测试，然后 OpenClaw 写发布清单",
                      text: $prompt, axis: .vertical)
                .lineLimit(3...7).focused($typing).accessibilityIdentifier("planPrompt")
            Button {
                if steps.isEmpty { preview() } else { confirmReplace = true }
            } label: {
                if resolving { ProgressView("正在拆分") }
                else { Label("拆成步骤", systemImage: "arrow.triangle.branch") }
            }.disabled(descriptionText.isEmpty || !online || descriptionText.unicodeScalars.count > 6000)
                .accessibilityIdentifier("suggestPlan")
        } header: {
            Text("描述任务，或在下方手动添加")
        } footer: {
            Text("点拆分时，\(host.name) 会用本地规则读取描述、候选设备与项目名、工具及会话状态。不会调用模型或启动任务。")
                .onTapGesture { typing = false }
        }
    }

    private var stepsSection: some View {
        Section {
            ForEach(Array(steps.enumerated()), id: \.element.id) { index, step in
                Button { typing = false; editing = step } label: {
                    draftRow(index, step)
                }.buttonStyle(.plain).accessibilityIdentifier("draftStep\(index)")
            }.onDelete(perform: delete)
            if steps.count < 10 {
                Button {
                    typing = false
                    editing = PlanDraftStep(after: Set(steps.suffix(1).map(\.id)))
                } label: { Label("添加步骤", systemImage: "plus.circle") }.accessibilityIdentifier("addPlanStep")
            }
        } header: {
            Text("执行顺序 · \(steps.count)/10")
        } footer: {
            if steps.count == 1 && !enoughSteps {
                Text("再添加一步，或设置预约时间、前置计划或会话空闲条件。")
            } else if targets.allSatisfy({ $0.session == nil }) {
                Text("目前只有独立对话。电脑需要登记协作主机，并开放可接续的项目会话。")
            } else {
                Text("点步骤可更换 Agent、选择前置条件或要求单独确认。向左滑动可删除。")
            }
        }
    }

    private func draftRow(_ index: Int, _ step: PlanDraftStep) -> some View {
        let target = targets.first { $0.id == step.target && $0.usable(waitForIdle: step.waitForIdle) }
        return HStack(alignment: .top, spacing: 12) {
            StepNumber(index: index)
            VStack(alignment: .leading, spacing: 5) {
                Text(step.text).lineLimit(2).foregroundStyle(.primary)
                if let target {
                    Text(target.name).font(.subheadline).foregroundStyle(.tint)
                    let asks = approval(target, step.ask).asks
                    Text(step.prerequisites(steps) + (step.waitForIdle ? " · 等会话空闲" : "") + (asks ? " · 先确认" : " · 自动执行"))
                        .font(.caption).foregroundStyle(asks ? Color.orange : .secondary)
                } else {
                    Label(WorkFailure(code: step.issue ?? "choose_agent").localizedDescription,
                          systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(.orange)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
        }.padding(.vertical, 4).contentShape(Rectangle())
    }

    private var options: some View {
        Section {
            TextField("计划名称（选填）", text: $title).focused($typing)
                .onSubmit { typing = false }
                .accessibilityIdentifier("planTitle")
            Picker("有效期", selection: $hours) {
                ForEach([1,3,6,12,24], id: \.self) { Text("\($0) 小时").tag($0) }
            }
            Toggle("预约启动", isOn: $scheduled)
                .onChange(of: scheduled) { typing = false }
                .disabled(!canSchedule && !scheduled)
                .accessibilityIdentifier("schedulePlan")
            if !canSchedule {
                Text("预约需要协作主机和所有执行设备在线，并支持预约启动。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if scheduled {
                DatePicker("最早开始", selection: $scheduledTime, displayedComponents: [.date, .hourAndMinute])
                Text("按手机当前时区选择。有效期从提交时算起，开始时间至少要比到期时间早 5 分钟。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if fleet.online[host.id]?.planTriggers == true || previous != nil {
                Button {
                    typing = false
                    selectingPrevious = true
                } label: {
                    LabeledContent("等待其他计划成功", value: previous?.name ?? "不等待")
                }.accessibilityIdentifier("choosePreviousPlan")
                if previous != nil {
                    Text("前置计划取消或到期，本计划也会取消。只传递完成状态，所有启动条件都满足后才执行。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            LabeledContent("执行模式", value: askAll ? "每步先确认" : mode.title)
            if steps.contains(where: { step in targets.contains { $0.id == step.target && $0.session == nil } }) {
                Toggle("对话步骤不使用偏好笔记", isOn: $omitMemory)
            }
        } header: { Text("协作设置") } footer: {
            Text("计划由 \(host.name) 保存。到期后停止派发，离线设备恢复连接后更新状态。")
                .onTapGesture { typing = false }
        }
    }

    private func delete(_ offsets: IndexSet) {
        for offset in offsets.sorted(by: >) where steps.indices.contains(offset) {
            let old = steps.remove(at: offset)
            for i in steps.indices where steps[i].after.remove(old.id) != nil {
                steps[i].after.formUnion(old.after)
            }
        }
        issue = nil
    }

    private func preview() {
        guard !resolving, online else { return }
        typing = false
        issue = nil
        resolving = true
        let choices = targets
        let input = PlanPreview(prompt: descriptionText, targets: choices)
        Task { @MainActor in
            defer { resolving = false }
            do {
                let reply: PlanSuggestion = try await Node(host).post("plans/preview", input)
                steps = try reply.draft(among: choices)
            } catch { issue = WorkFailure.describe(error) }
        }
    }

    private func approval(_ target: PlanTarget, _ ask: Bool) -> ApprovalPlan {
        fleet.approval(for: target.device, action: target.action, project: target.project, mode: mode,
                       askOnce: ask || askAll, fallback: target.session == nil ? automaticChat : automaticResume)
    }

    private func prepare() {
        typing = false
        issue = nil
        let custom = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let now = Calendar.current.dateComponents([.month, .day, .hour, .minute], from: .now)
        let name = custom.isEmpty ? String(format: "协作计划 %02d-%02d %02d:%02d",
                                              now.month ?? 0, now.day ?? 0, now.hour ?? 0, now.minute ?? 0) : custom
        do {
            guard !scheduled || canSchedule else { throw WorkFailure(code: "schedule_unavailable") }
            let date = Calendar.current.dateInterval(of: .minute, for: scheduledTime)?.start ?? scheduledTime
            review = try PlanLaunch(host: host, title: name, hours: hours, steps: steps, targets: targets,
                                    collectFiles: receivesFiles, omitMemory: omitMemory,
                                    startAt: scheduled ? Int(date.timeIntervalSince1970) : nil,
                                    previous: previous, approval: approval)
        } catch { issue = WorkFailure.describe(error) }
    }

    private func check(_ plan: PlanLaunch) -> Bool {
        guard online, plan.startAt == nil || canSchedule else { return false }
        let current = targets
        return plan.items.allSatisfy { item in
            guard let target = current.first(where: { $0.id == item.target.id }),
                  target.usable(waitForIdle: item.waitForIdle),
                  (plan.previous == nil && plan.items.count > 1) || target.supportsTriggers,
                  target.tool == item.target.tool, target.project == item.target.project,
                  item.waitForIdle || target.session == item.target.session,
                  !item.immediateResume || target.checksPlanSession == item.target.checksPlanSession,
                  target.device.address == item.target.device.address,
                  !item.task.collect || (target.offersFiles && receivesFiles) else { return false }
            return !item.task.wouldStart || !approval(target, false).asks
        }
    }
}

private struct PreviousPlanPicker: View {
    @Environment(\.dismiss) private var dismiss
    let host: Device
    @Binding var selected: PlanPrerequisite?
    @State private var records: [PlanRecord]?
    @State private var issue: String?

    var body: some View {
        NavigationStack {
            List {
                Button("不等待其他计划") { selected = nil; dismiss() }
                Section("在 \(host.name) 上等待以下计划成功") {
                    if let issue {
                        Text(issue).foregroundStyle(.orange)
                        Button("重新加载") { Task { await refresh() } }
                    } else if let records {
                        if records.isEmpty { Text("暂无进行中的计划").foregroundStyle(.secondary) }
                        ForEach(records) { record in
                            Button {
                                selected = PlanPrerequisite(id: record.id, title: record.title)
                                dismiss()
                            } label: {
                                VStack(alignment: .leading, spacing: 5) {
                                    HStack {
                                        Text(record.title).foregroundStyle(.primary)
                                        if selected?.id == record.id { Image(systemName: "checkmark") }
                                    }
                                    Text("\(record.label) · \(record.completed)/\(record.steps.count) 步 · \(record.id.prefix(8))")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }.accessibilityIdentifier("previousPlan-" + record.title)
                        }
                    } else { ProgressView("正在读取计划") }
                }
            }
            .navigationTitle("选择前置计划").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
            .task { await refresh() }
            .refreshable { await refresh() }
        }
    }

    private func refresh() async {
        issue = nil
        do {
            records = try await Node(host).plans().filter { ["linking", "running", "attention", "paused"].contains($0.phase) }
        } catch { issue = WorkFailure.describe(error) }
    }
}

struct StepNumber: View {
    let index: Int
    var body: some View {
        Text("\(index+1)").font(.callout.weight(.semibold)).monospacedDigit()
            .foregroundStyle(.tint).frame(width: 30, height: 30)
            .background(Color.accentColor.opacity(0.12), in: Circle())
    }
}
