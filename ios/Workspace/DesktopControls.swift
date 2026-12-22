import SwiftUI

struct DesktopLiveBar: View {
    @ObservedObject var link: DesktopConnection
    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Image(systemName: "cursorarrow.click").accessibilityHidden(true)
                Text(link.phase?.label ?? "正在检查")
                    .accessibilityIdentifier("desktopPhase")
                Spacer()
                if let until = link.until, link.phase != .closing {
                    Text(timerInterval: Date.distantPast...until, countsDown: true).monospacedDigit()
                        .multilineTextAlignment(.trailing).frame(maxWidth: 80)
                }
            }.font(.subheadline.weight(.medium))
            HStack(spacing: 14) {
                Button("我来接管") { link.stop(takeover: true) }
                    .buttonStyle(.bordered).accessibilityIdentifier("desktopTakeover")
                Button("停止并退出") { link.stop(takeover: false) }
                    .buttonStyle(.borderedProminent).tint(.red).accessibilityIdentifier("desktopStop")
            }.disabled(link.phase == .closing).controlSize(.large)
        }.padding().background(.black)
    }
}

struct DesktopResultView: View {
    let event: DesktopEvent
    let check: () -> Void
    let clear: () -> Void
    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 14) {
                Image(systemName: event.requiresCheck ? "exclamationmark.triangle" : "info.circle")
                    .foregroundStyle(event.requiresCheck ? .orange : .white)
                Text(event.summary).font(.footnote).frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("desktopResult")
                if !event.requiresCheck {
                    Button("收起结果", systemImage: "xmark.circle.fill", action: clear)
                        .labelStyle(.iconOnly).font(.title3)
                }
            }
            if event.requiresCheck {
                HStack {
                    Button("再次核实退出", action: check)
                    Button("我已在 Mac 上核对", action: clear)
                }.buttonStyle(.bordered).font(.footnote)
            }
        }.padding(.horizontal).padding(.vertical,10).background(.black)
    }
}

struct DesktopComposer: View {
    @Environment(\.dismiss) private var dismiss
    let device: Device
    let send: (DesktopRequest) -> Void
    @State private var report: DesktopReport?
    @State private var reason: DesktopReason?
    @State private var prompt = ""
    @State private var seconds = 30
    @State private var confirming = false
    @State private var submitted = false
    @FocusState private var entering: Bool

    private var text: String { prompt.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var ready: Bool {
        report?.status == "ready" && reason != nil && (1...2000).contains(text.unicodeScalars.count) &&
            !text.contains("\0") && !submitted
    }

    var body: some View {
        NavigationStack {
            Form {
                if let report {
                    Section {
                        Label(device.name, systemImage: "laptopcomputer")
                        Text(DesktopEvent.message(report.status)).font(.callout).foregroundStyle(.secondary)
                        if report.status != "ready" {
                            Button("重新检查") { Task { await refresh() } }
                        }
                    } footer: {
                        Text("实验功能。仅在现有会话、终端和预览无法完成任务时使用。Skydive 可以看见屏幕并操作已登录的应用，会消耗你的用量。")
                            .onTapGesture { entering = false }
                    }
                    if report.status == "ready" {
                        Section("使用原因") {
                            ForEach(DesktopReason.allCases) { choice in
                                Button {
                                    reason = choice
                                    entering = false
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: reason == choice ? "checkmark.circle.fill" : "circle")
                                            .foregroundStyle(reason == choice ? Color.indigo : .secondary)
                                        Text(choice.label).frame(maxWidth: .infinity, alignment: .leading)
                                    }.contentShape(Rectangle())
                                }.buttonStyle(.plain).accessibilityIdentifier("desktopReason-" + choice.rawValue)
                                    .accessibilityValue(reason == choice ? "已选择" : "未选择")
                            }
                        }
                        Section {
                            TextField("输入一次性文字指令，不要包含密码或密钥",
                                      text: $prompt,axis:.vertical)
                                .lineLimit(3...8).focused($entering).accessibilityIdentifier("desktopPrompt")
                            Picker("最长时间", selection: $seconds) {
                                ForEach([15,30,60,90],id:\.self) { Text("\($0) 秒").tag($0) }
                            }.pickerStyle(.segmented).accessibilityIdentifier("desktopDuration")
                        } header: { Text("本次请求与时间上限") } footer: {
                            Text("不会开启语音。结束、超时或离开观看时，将请求停止并退出本次 Skydive。已发生的操作不能自动撤回。")
                                .onTapGesture { entering = false }
                        }
                    }
                    if !report.history.isEmpty {
                        Section("本机协助记录") {
                            ForEach(report.history) { entry in
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(entry.reason.label).font(.subheadline.weight(.medium))
                                    Text(entry.explanation).font(.caption).foregroundStyle(.secondary)
                                    HStack {
                                        Text(Date(timeIntervalSince1970:entry.created),
                                             format:.dateTime.month().day().hour().minute())
                                        Spacer()
                                        if let time = entry.elapsed {
                                            Text("\(time, specifier: "%.1f") 秒")
                                        }
                                    }.font(.caption2).foregroundStyle(.secondary)
                                }.padding(.vertical, 4)
                            }
                        }
                    }
                } else { ProgressView("正在检查 Mac") }
            }
            .scrollDismissesKeyboard(.immediately)
            .navigationTitle("Skydive 协助").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("取消") { dismiss() } }
                if report?.status == "ready" {
                    ToolbarItem(placement:.confirmationAction) {
                        Button("核对") { entering = false; confirming = true }
                            .disabled(!ready).accessibilityIdentifier("reviewDesktop")
                    }
                }
            }
            .confirmationDialog("允许 Skydive 操作 \(device.name)？", isPresented:$confirming, titleVisibility:.visible) {
                Button("仅允许本次，最多 \(seconds) 秒") {
                    guard let reason, ready else { return }
                    submitted = true
                    send(DesktopRequest(prompt:text,reason:reason,seconds:seconds,confirmed:true))
                    dismiss()
                }.accessibilityIdentifier("allowDesktopOnce")
                Button("返回核对", role:.cancel) {}
            } message: { Text(text) }
            .task { await refresh() }
        }.foregroundStyle(.primary).tint(.indigo)
    }

    private func refresh() async {
        do {
            let response: DesktopReport = try await Node(device).get("skydive")
            guard response.history.count <= 24,
                  Set(response.history.map(\.id)).count == response.history.count else { throw NodeError.reply }
            if !Task.isCancelled { report = response }
        } catch {
            if !Task.isCancelled { report = DesktopReport(status:"unavailable",history:[]) }
        }
    }
}
