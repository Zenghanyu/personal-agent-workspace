import SwiftUI

struct AssistantSettingsPage: View {
    let device: Device
    @EnvironmentObject private var fleet: Fleet
    @Environment(\.scenePhase) private var phase
    @State private var original: AssistantProfile?
    @State private var draft = ProfileEdits(version: "", model: "default", enabled: false, notes: "")
    @State private var loading = false
    @State private var saving = false
    @State private var saved = false
    @State private var failure: String?
    @State private var confirming = false
    @FocusState private var editing: Bool
    private var allowed: Bool { fleet.supportsAssistantSettings(device) }

    var body: some View {
        Form {
            if !allowed {
                ContentUnavailableView("主机未连接或权限已变更", systemImage: "lock")
            } else if let original {
                Section {
                    LabeledContent("主机默认", value: AssistantProfile.name(original.defaultModel))
                    Picker("对话模型",selection: $draft.model) {
                        ForEach(original.choices,id:\.self) { key in
                            Text(AssistantProfile.name(key)).tag(key)
                        }
                        if !original.choices.contains(draft.model) {
                            Text("已不可用").tag(draft.model)
                        }
                    }.accessibilityIdentifier("chatModel")
                } footer: {
                    Text(original.choices.count == 1 ?
                         "目前只开放主机默认模型。可在主机端添加可选模型。" :
                         "不同模型的价格不同。此选项只影响这台手机的助手对话。")
                }
                Section {
                    Toggle("对话使用偏好", isOn: $draft.enabled)
                        .accessibilityIdentifier("enableMemory")
                    ZStack(alignment: .topLeading) {
                        if draft.notes.isEmpty {
                            Text("例如，先给结论，再列步骤。代码示例优先用 Ruby。")
                                .foregroundStyle(.secondary).padding(.top, 8).padding(.leading, 4)
                                .allowsHitTesting(false)
                        }
                        TextEditor(text: $draft.notes).scrollContentBackground(.hidden)
                            .focused($editing).frame(minHeight: 138)
                            .accessibilityLabel("偏好笔记").accessibilityIdentifier("memoryNotes")
                    }
                    HStack {
                        if !draft.notes.isEmpty {
                            Button("清空笔记",role:.destructive) {
                                editing = false
                                draft.notes = ""
                                draft.enabled = false
                            }.buttonStyle(.borderless)
                        }
                        Spacer()
                        Text("\(draft.notes.unicodeScalars.count) / 1800")
                            .monospacedDigit().foregroundStyle(draft.notes.unicodeScalars.count > 1800 ? .red : Color.secondary)
                    }.font(.footnote)
                } header: { Text("长期记忆") }
                  footer: {
                      Text("由你手动填写，保存在已配对主机。开启后会随新的助手对话发给模型。关闭仍保留笔记，清空后需保存。请勿填写密码或密钥。")
                  }
                Section {
                    if saving { ProgressView("正在保存") }
                    else {
                        Button("保存设置") { editing = false; confirming = true }
                            .disabled(draft == original.edits || !draft.valid || !original.choices.contains(draft.model))
                            .accessibilityIdentifier("savePreferences")
                    }
                    if saved && draft == original.edits {
                        Label("已保存",systemImage:"checkmark.circle").foregroundStyle(.green)
                            .accessibilityIdentifier("memorySaved")
                    }
                } footer: {
                    Text("保存后，模型从新的上下文开始。已有消息仍保留在历史中。接续电脑上的工作和发送运行状态摘要时不附带笔记。")
                }
                .disabled(saving)
            } else if loading { ProgressView("正在读取") }
            if let failure {
                Section {
                    Text(failure).foregroundStyle(.red)
                    Button("重新载入主机设置") { Task { await load() } }
                }
            }
        }
        .navigationTitle("模型与记忆").navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.immediately)
        .disabled(saving)
        .opacity(phase == .active ? 1 : 0)
        .task(id: allowed) {
            if allowed { await load() }
            else {
                original = nil
                draft = .init(version: "", model: "default", enabled: false, notes: "")
            }
        }
        .confirmationDialog("保存这台手机的助手设置？",isPresented: $confirming,titleVisibility: .visible) {
            Button("确认保存") { Task { await save() } }
            Button("取消",role:.cancel) {}
        } message: {
            Text(confirmation)
        }
    }

    private var confirmation: String {
        let name = AssistantProfile.name(draft.model)
        let effect = draft.enabled ? "开启偏好笔记" : (draft.notes.isEmpty ? "不保留偏好笔记" : "保留笔记，暂停使用")
        return "对话模型将使用「\(name)」，\(effect)。修改不会清除旧对话，尚未执行的对话需要重新提交。"
    }

    private func load() async {
        guard !loading, !saving, allowed else { return }
        loading = true
        defer { loading = false }
        do {
            let item = try await Node(device).assistantProfile()
            guard allowed, !Task.isCancelled else { return }
            original = item
            draft = item.edits
            saved = false
            failure = nil
        } catch { if !Task.isCancelled { failure = WorkFailure.describe(error) } }
    }

    private func save() async {
        guard !saving, allowed, draft.valid, original?.choices.contains(draft.model) == true else { return }
        saving = true
        defer { saving = false }
        do {
            let item = try await Node(device).saveProfile(draft)
            guard allowed else { return }
            original = item
            draft = item.edits
            saved = true
            failure = nil
        } catch {
            saved = false
            failure = WorkFailure.describe(error)
        }
    }
}

struct UsagePage: View {
    let device: Device
    @EnvironmentObject private var fleet: Fleet
    @State private var days = 30
    @State private var report: UsageReport?
    @State private var failure: String?
    private var allowed: Bool { fleet.supportsAssistantSettings(device) }

    var body: some View {
        List {
            Picker("统计范围",selection:$days) {
                Text("近 7 天").tag(7)
                Text("近 30 天").tag(30)
                Text("近 90 天").tag(90)
            }.pickerStyle(.segmented)
            if !allowed {
                ContentUnavailableView("主机未连接或权限已变更", systemImage: "lock")
            } else if let report {
                if report.models.isEmpty {
                    ContentUnavailableView("这段时间没有已完成的对话", systemImage:"bubble.left")
                } else {
                    ForEach(report.models) { row in
                        Section(AssistantProfile.name(row.model)) {
                            LabeledContent("已完成",value:"\(row.completed) 次")
                            LabeledContent("处理时间", value: Duration.seconds(row.seconds)
                                .formatted(.units(allowed:[.days,.hours,.minutes,.seconds],maximumUnitCount:2)))
                            if row.reported > 0 {
                                LabeledContent("已知用量", value:row.tokens.formatted() + " tokens")
                                if row.inputs > 0 || row.outputs > 0 {
                                    LabeledContent("输入",value:row.inputs.formatted())
                                    LabeledContent("输出",value:row.outputs.formatted())
                                    if row.cacheReports > 0 {
                                        LabeledContent("其中缓存命中",value:row.cached.formatted())
                                    }
                                }
                            }
                            if row.priced > 0 {
                                VStack(alignment:.leading,spacing:5) {
                                    Text("预估费用 · 美元").font(.caption).foregroundStyle(.secondary)
                                    Text(row.estimate).font(.headline.monospacedDigit())
                                }
                            }
                            if row.priced != row.completed {
                                Text("\(row.completed - row.priced) 次缺少价格或明细，未计入费用。")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                Section {
                    if let url = URL(string:"https://api-docs.deepseek.com/quick_start/pricing") {
                        Link("查看 DeepSeek 官方价格",destination:url)
                    }
                } footer: {
                    Text("只统计这台手机与当前主机已完成的助手对话。接续任务和其他客户端不在内。按所选模型及网关用量，用低峰和高峰单价估算范围，缺少缓存明细时使用上下限。实际扣费以服务商账单为准。价格参考日期 \(report.priceVersion)。")
                }
            } else if let failure {
                Text(failure).foregroundStyle(.secondary)
                Button("重新载入") { Task { await load() } }
            } else { ProgressView("正在统计") }
        }
        .navigationTitle("用量与费用").navigationBarTitleDisplayMode(.inline)
        .task(id:"\(days)-\(allowed)") { await load() }
        .refreshable { await load() }
    }

    private func load() async {
        guard allowed else { report = nil; return }
        let period = days
        failure = nil
        if report?.days != period { report = nil }
        do {
            let item = try await Node(device).usage(days:period)
            guard !Task.isCancelled, allowed, days == period else { return }
            report = item
        } catch {
            guard !Task.isCancelled, days == period else { return }
            report = nil
            failure = WorkFailure.describe(error)
        }
    }
}
