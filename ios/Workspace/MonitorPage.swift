import SwiftUI

struct MonitorPage: View {
    let device: Device
    @EnvironmentObject private var fleet: Fleet
    @Environment(\.scenePhase) private var phase
    @State private var sample: MonitorReport?
    @State private var failure: String?
    @State private var byMemory = false
    @State private var checking = false
    @State private var reviewing: DiagnosticRequest?
    @State private var log: ObservedService?
    @State private var revision = 0
    @AppStorage("mode") private var mode: Autonomy = .autonomous
    @AppStorage("automaticChat") private var automaticChat = true

    private var status: DeviceStatus? { fleet.monitorStatus(device) }
    private var active: Bool { status != nil && phase == .active }
    private var watching: Bool { active && log == nil && reviewing == nil }

    var body: some View {
        List {
            if let status, active {
                if let failure {
                    Section {
                        Text(failure).foregroundStyle(.secondary)
                        Button("重试") { revision += 1 }
                    }
                }
                if let sample {
                    Section {
                        HStack {
                            Label(device.name, systemImage: device.icon).font(.headline)
                            Spacer()
                            if checking { ProgressView() }
                        }
                        HStack {
                            resource("CPU", status.cpu)
                            Spacer()
                            resource("内存", status.memory)
                            Spacer()
                            resource("磁盘", status.disk)
                        }
                        if let host = fleet.host, fleet.online[host.id]?.grants.contains("chat") == true {
                            Button("请助手分析", systemImage: "bubble.left.and.text.bubble.right") {
                                let plan = fleet.approval(for: host, action: "chat", mode: mode, fallback: automaticChat)
                                reviewing = DiagnosticRequest(host: host, request: Submission(
                                    thread: UUID().uuidString.lowercased(), prompt: sample.summary(status),
                                    ref: nil, mode: plan.mode, automatic: plan.automatic,
                                    omitMemory: fleet.online[host.id]?.assistantSettings == true))
                            }.disabled(failure != nil)
                        }
                    } footer: {
                        Text("进程采样于 \(Date(timeIntervalSince1970: sample.timestamp), style: .time)。此页面打开时每 15 秒更新。")
                    }
                    services(sample.sources)
                    processes(sample)
                } else if failure == nil {
                    ProgressView("正在获取运行状态")
                }
            } else {
                ContentUnavailableView("运行状态暂不可用", systemImage: "lock",
                    description: Text("请检查设备连接和只读监测权限。"))
            }
        }
        .navigationTitle("运行状态").navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $log) { entry in MonitorLog(device: device, source: entry) }
        .sheet(item: $reviewing) { details in
            DiagnosticPreview(source: device, details: details)
        }
        .onChange(of: active) {
            if !active { sample = nil; failure = nil; reviewing = nil }
        }
        .task(id: "\(watching)-\(revision)") {
            guard watching else { return }
            while !Task.isCancelled {
                await update()
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
            }
        }
        .refreshable { await fleet.refresh(device, waitForFiles: false); await update() }
    }

    private func resource(_ name: String, _ value: Double) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(name).font(.caption).foregroundStyle(.secondary)
            Text(value / 100, format: .percent.precision(.fractionLength(0)))
                .font(.title2.monospacedDigit().weight(.medium))
        }
    }

    @ViewBuilder private func services(_ sources: [ObservedService]) -> some View {
        let logs = sources.filter(\.log)
        let apps = sources.filter { !$0.log }
        if !apps.isEmpty {
            Section("服务和容器") {
                ForEach(apps) { source in
                    LabeledContent {
                        Text(source.description)
                            .foregroundStyle(source.problem ? Color.red : source.state == "running" ? .green : .secondary)
                    } label: { Label(source.label, systemImage: source.container ? "shippingbox" : "gearshape.2") }
                }
            }
        }
        if !logs.isEmpty {
            Section("已授权日志") {
                ForEach(logs) { source in
                    Button { log = source } label: {
                        Label(source.label, systemImage: "doc.plaintext")
                    }.accessibilityIdentifier("viewMonitorLog." + source.label)
                }
            }
        }
        if sources.isEmpty {
            Section {
                Text("设备端还没有指定服务、容器或日志。").font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private func processes(_ sample: MonitorReport) -> some View {
        let records = sample.processes.sorted { byMemory ? $0.memory > $1.memory : $0.cpu > $1.cpu }
        Section {
            Picker("排序", selection: $byMemory) {
                Text("CPU").tag(false)
                Text("内存").tag(true)
            }.pickerStyle(.segmented)
            ForEach(records.prefix(20)) { process in
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(process.name).lineLimit(1)
                        Text("PID \(String(process.pid))").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 4) {
                        Text(process.cpu / 100, format: .percent.precision(.fractionLength(1))).monospacedDigit()
                        Text(ByteCountFormatter.string(fromByteCount: process.memory, countStyle: .memory))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }.padding(.vertical, 3)
            }
        } header: { Text("当前账号的进程 · 共 \(sample.total) 个") }
          footer: { Text("显示所选指标最高的 20 个进程。单个进程占满一核为 100%，多核时可以超过 100%。") }
    }

    private func update() async {
        guard watching, !checking else { return }
        checking = true
        defer { checking = false }
        do {
            let report = try await Node(device).diagnostics()
            guard !Task.isCancelled, watching else { return }
            sample = report
            failure = nil
        } catch {
            guard !Task.isCancelled else { return }
            sample = nil
            failure = WorkFailure.describe(error)
        }
    }
}

private struct MonitorLog: View {
    let device: Device
    let source: ObservedService
    @EnvironmentObject private var fleet: Fleet
    @Environment(\.scenePhase) private var phase
    @State private var lines: MonitorLines?
    @State private var failed = false
    @State private var revision = 0
    private var allowed: Bool { phase == .active && fleet.monitorStatus(device) != nil }

    var body: some View {
        List {
            if !allowed || failed {
                ContentUnavailableView("暂时无法读取日志", systemImage: "doc.badge.ellipsis",
                    description: Text("检查连接、监测权限和设备端配置后再试。"))
            } else if let lines {
                Section {
                    if lines.lines.isEmpty { Text("日志为空").foregroundStyle(.secondary) }
                    Text(lines.lines.joined(separator: "\n")).font(.system(.footnote, design: .monospaced))
                        .textSelection(.enabled).accessibilityIdentifier("monitorLogText")
                } header: { Text(lines.truncated ? "仅显示最近的部分内容" : "最新记录") }
                  footer: { Text("仅在打开或手动刷新时读取。日志不会附在助手分析请求中。") }
            } else { ProgressView("正在读取") }
        }
        .navigationTitle(source.label).navigationBarTitleDisplayMode(.inline)
        .toolbar { Button("刷新", systemImage: "arrow.clockwise") { revision += 1 } }
        .onChange(of: allowed) { if !allowed { lines = nil } }
        .task(id: "\(allowed)-\(revision)") {
            guard allowed else { return }
            failed = false
            do {
                let tail = try await Node(device).logTail(source)
                guard !Task.isCancelled, allowed else { return }
                lines = tail
            } catch {
                guard !Task.isCancelled else { return }
                lines = nil
                failed = true
            }
        }
    }
}

private struct DiagnosticRequest: Identifiable {
    let host: Device
    let request: Submission
    var id: String { request.id }
}

private struct DiagnosticPreview: View {
    let source: Device
    let details: DiagnosticRequest
    @EnvironmentObject private var fleet: Fleet
    @Environment(\.dismiss) private var dismiss
    @State private var sending = false
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(details.request.prompt).lineSpacing(5)
                } header: { Text("发给 \(details.host.name) 上的助手") }
                  footer: { Text("只发送以上数字摘要，按当前对话权限处理。设备名称、进程列表和日志不会一同发送。") }
                if let failure { Text(failure).font(.footnote).foregroundStyle(.red) }
                Button("发送摘要") { Task { await send() } }.disabled(sending)
            }
            .navigationTitle("确认分析内容").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("取消") { dismiss() }.disabled(sending) }
            .interactiveDismissDisabled(sending)
        }
    }

    private func send() async {
        guard !sending else { return }
        guard fleet.monitorStatus(source) != nil, fleet.host?.client == details.host.client,
              fleet.online[details.host.id]?.grants.contains("chat") == true else {
            failure = "请检查设备连接和当前权限。"
            return
        }
        sending = true
        defer { sending = false }
        do {
            let sourceStatus = try await Node(source).status()
            guard sourceStatus.id == source.id, sourceStatus.grants.contains("monitor"),
                  fleet.host?.client == details.host.client, fleet.monitorStatus(source) != nil
            else { throw NodeError.forbidden }
            let job = try await Node(details.host).submit(details.request)
            guard job.action == "chat", job.id == details.request.id, job.thread == details.request.thread,
                  fleet.host?.client == details.host.client else { throw NodeError.reply }
            fleet.record(job, on: details.host)
            dismiss()
            fleet.open(LocatedJob(device: details.host, item: job))
        } catch { failure = WorkFailure.describe(error) }
    }
}
