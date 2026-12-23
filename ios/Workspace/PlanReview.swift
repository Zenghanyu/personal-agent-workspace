import SwiftUI

struct StepEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var step: PlanDraftStep
    let previous: [PlanDraftStep]
    let targets: [PlanTarget]
    let forceAsk: Bool
    let save: (PlanDraftStep) -> Void
    @State private var choosing = false
    @FocusState private var focused: Bool

    private var target: PlanTarget? { targets.first { $0.id == step.target } }
    var body: some View {
        NavigationStack {
            Form {
                Section("交给谁") {
                    Button {
                        focused = false
                        choosing = true
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(target?.name ?? "选择设备与 Agent")
                                if let target { Text(target.subtitle).font(.caption).foregroundStyle(.secondary) }
                            }.frame(maxWidth: .infinity, alignment: .leading)
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityIdentifier("choosePlanTarget")
                    if let target, target.canWait {
                        Toggle("等会话空闲再执行", isOn: $step.waitForIdle)
                            .disabled(!target.available && step.waitForIdle)
                            .accessibilityIdentifier("waitForIdle")
                        if step.waitForIdle || !target.available {
                            Text("只等待选中的会话。到期仍未空闲就停止等待，不会改派给其他 Agent。")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
                Section("这一步的要求") {
                    TextField("输入具体任务", text: $step.prompt, axis: .vertical)
                        .focused($focused).lineLimit(3...10).accessibilityIdentifier("stepPrompt")
                    if forceAsk { Label("执行前先确认", systemImage: "hand.raised") }
                    else { Toggle("这一步先向我确认", isOn: $step.ask).accessibilityIdentifier("askStep") }
                }
                if !previous.isEmpty {
                    Section {
                        ForEach(Array(previous.enumerated()), id: \.element.id) { i, parent in
                            Button {
                                focused = false
                                if !step.after.insert(parent.id).inserted { step.after.remove(parent.id) }
                            } label: {
                                HStack {
                                    Text("\(i+1). \(parent.text)").lineLimit(2)
                                        .frame(maxWidth: .infinity, alignment: .leading).foregroundStyle(.primary)
                                    Image(systemName: step.after.contains(parent.id) ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(step.after.contains(parent.id) ? Color.accentColor : .secondary)
                                }.contentShape(Rectangle())
                            }.accessibilityIdentifier("dependency\(i)")
                                .accessibilityValue(step.after.contains(parent.id) ? "已选" : "未选")
                        }
                    } header: { Text("等哪些步骤完成") } footer: {
                        Text("勾选的步骤全部成功后才会启动。不勾选表示可以立即并行执行。前一步的回答和文件不会自动传给这一步。")
                            .onTapGesture { focused = false }
                    }
                }
            }
            .scrollDismissesKeyboard(.immediately)
            .navigationTitle("步骤 \(previous.count + 1)").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { step.issue = nil; save(step); dismiss() }
                        .accessibilityIdentifier("saveStep")
                        .disabled(target?.usable(waitForIdle: step.waitForIdle) != true ||
                                  !(1...16000).contains(step.text.unicodeScalars.count))
                }
            }
            .navigationDestination(isPresented: $choosing) {
                PlanTargetPicker(targets: targets, choice: step.target) { target in
                    step.waitForIdle = target.canWait && (!target.available || (step.target == target.id && step.waitForIdle))
                    step.target = target.id
                    choosing = false
                }
            }
        }
    }
}

private struct PlanTargetPicker: View {
    let targets: [PlanTarget]
    let choice: String?
    let select: (PlanTarget) -> Void
    @State private var search = ""
    private var visible: [PlanTarget] {
        targets.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) ||
            $0.device.pairingName.localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        List {
            ForEach(visible) { target in
                Button { select(target) } label: {
                    HStack(spacing: 12) {
                        Image(systemName: target.device.icon).frame(width: 26).foregroundStyle(.tint)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(target.name).foregroundStyle(.primary)
                            Text(target.subtitle).font(.caption).foregroundStyle(.secondary)
                            if target.canWait && !target.available {
                                Text("选中后将等待此会话空闲").font(.caption).foregroundStyle(.tint)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        if target.id == choice { Image(systemName: "checkmark") }
                    }.padding(.vertical, 3).contentShape(Rectangle())
                }.disabled(!target.available && !target.canWait).accessibilityIdentifier("pickAgent-" + target.tool)
            }
        }.overlay {
            if visible.isEmpty { ContentUnavailableView("没有匹配的会话", systemImage: "magnifyingglass") }
        }.searchable(text: $search, prompt: "设备、项目或工具").navigationTitle("选择执行对象")
    }
}

struct PlanReview: View {
    @Environment(\.dismiss) private var dismiss
    let plan: PlanLaunch
    let stillAllowed: () -> Bool
    let finish: (PlanLaunch.Outcome) -> Void
    @State private var sending = false
    @State private var issue: String?
    private var conditional: Bool { plan.previous != nil || plan.items.contains(where: \.waitForIdle) }
    private var action: String {
        if plan.startAt != nil { return "预约" }
        return conditional ? "登记" : "启动"
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(plan.title).font(.headline)
                    LabeledContent("协作主机", value: plan.host.name)
                    LabeledContent("有效期", value: "\(plan.hours) 小时")
                    if let previous = plan.previous {
                        LabeledContent("等待成功", value: previous.name)
                        Text("前置计划取消或到期时，本计划也会取消。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if let startAt = plan.startAt {
                        LabeledContent("最早开始", value: Date(timeIntervalSince1970: Double(startAt))
                            .formatted(date: .abbreviated, time: .shortened))
                        Text("现在登记，到时按步骤依赖与权限执行。设备离线可能延后开始，有效期不会顺延。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                ForEach(Array(plan.items.enumerated()), id: \.element.id) { index, item in
                    Section {
                        let positions = plan.items.indices.filter { item.after.contains(plan.items[$0].id) }
                        Text(item.target.name).font(.headline)
                        Text(item.target.subtitle).font(.caption).foregroundStyle(.secondary)
                        Text(item.task.prompt).textSelection(.enabled)
                        Label(positions.isEmpty ? (conditional ? "启动条件满足后可执行" :
                              (plan.startAt == nil ? "计划启动后即可执行" : "到预约时间后可执行")) :
                              "等待步骤 " + positions.map { String($0+1) }.joined(separator: "、"),
                              systemImage: positions.isEmpty ? "play.circle" : "link")
                            .font(.subheadline).foregroundStyle(.secondary)
                        if item.waitForIdle {
                            Label("等待此会话空闲，不会改派", systemImage: "hourglass")
                                .font(.subheadline).foregroundStyle(.secondary)
                        } else if item.immediateResume {
                            if item.task.sessionUpdated != nil {
                                Label("执行前核对会话。若有更新，此步骤会停止。", systemImage: "clock.badge.checkmark")
                                    .font(.footnote).foregroundStyle(.secondary)
                                    .accessibilityIdentifier("checkPlanSession")
                            } else {
                                Label("这台设备无法核对会话版本，建议先更新电脑端。", systemImage: "exclamationmark.triangle")
                                    .font(.footnote).foregroundStyle(.orange)
                            }
                        }
                        Label(item.task.wouldStart ? "允许直接执行" : "执行前向我确认",
                              systemImage: item.task.wouldStart ? "checkmark.shield" : "hand.raised")
                            .font(.subheadline).foregroundStyle(item.task.wouldStart ? Color.secondary : .orange)
                        if item.task.collect {
                            Label("接收任务成品", systemImage: "tray.and.arrow.down").font(.subheadline)
                        }
                        if item.task.omitMemory {
                            Label("不使用偏好笔记", systemImage: "note.text").font(.subheadline)
                        }
                    } header: { Text("步骤 \(index+1)") }
                }
                Section {
                    Text("主机保存标题、项目名、工具、依赖与进度。各设备收到自己负责的指令，按原权限使用模型和工具。步骤间只同步状态，不会自动传送答案和文件。")
                    Text("启动后，即使手机离线也会继续执行。取消不能撤回已经发生的操作。")
                }.font(.footnote).foregroundStyle(.secondary)
            }
            .interactiveDismissDisabled(sending)
            .navigationTitle("核对协作计划").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("返回修改") { dismiss() }.disabled(sending) }
            }
            .safeAreaInset(edge: .bottom) {
                Button(action: publish) {
                    HStack {
                        if sending { ProgressView().tint(.white) }
                        Text(sending ? "正在登记步骤" : "\(action) \(plan.items.count) 步协作")
                            .fontWeight(.semibold)
                    }.frame(maxWidth: .infinity).padding(.vertical, 6)
                }.buttonStyle(.borderedProminent).disabled(sending || issue != nil)
                    .accessibilityIdentifier("startPlan").padding().background(.bar)
            }
            .alert("计划尚未启动", isPresented: Binding(get: { issue != nil },
                   set: { if !$0 { dismiss() } })) {
                Button("返回核对") { dismiss() }
            } message: { Text(issue ?? "") }
        }
    }

    private func publish() {
        guard !sending else { return }
        guard stillAllowed() else { issue = "设备、会话或权限已经变化。请重新核对每一步。"; return }
        sending = true
        Task { @MainActor in
            do { finish(try await plan.publish()) }
            catch { sending = false; issue = WorkFailure.describe(error) }
        }
    }
}
