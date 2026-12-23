import SwiftUI

/// Cache writes are always started by an explicit action on one file and one destination.
struct CacheSection: View {
    let device: Device
    let file: Delivery
    @EnvironmentObject private var fleet: Fleet
    @Binding var destination: Device?
    @State private var deleting = false
    @State private var failure: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if let cache = file.cache {
            Section {
                Label(cache.until, systemImage: "clock")
                if let source = fleet.devices.first(where: { $0.id == cache.source }) {
                    LabeledContent("原设备", value: source.name)
                }
                if device.grants.contains("upload") && fleet.online[device.id] != nil {
                    Button("移除暂存副本", role: .destructive) { deleting = true }
                }
                if let failure { Text(failure).foregroundStyle(.secondary).font(.callout) }
            } header: { Text("暂存副本") } footer: {
                Text("到期后目标设备会清除副本。已下载或另存到手机的文件不受影响。")
            }
            .confirmationDialog("只移除 \(device.name) 上的这个暂存副本？", isPresented: $deleting, titleVisibility: .visible) {
                Button("确认移除", role: .destructive) {
                    Task {
                        do {
                            try await Node(device).removeCopy(file.id)
                            dismiss()
                            await fleet.synchronizeFiles(device, force: true)
                        } catch { failure = CopyIssue.explain(error) }
                    }
                }
                Button("取消", role: .cancel) {}
            }
        } else {
            let copies = fleet.replicas(file, from: device)
            let available = fleet.cacheTargets(from: device).filter { candidate in
                !copies.contains { $0.device.client == candidate.client }
            }
            if !copies.isEmpty || !available.isEmpty {
                Section {
                    ForEach(copies) { copy in
                        NavigationLink {
                            DeliveryDetail(file: copy.file, device: copy.device)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Label("从 \(copy.device.name) 打开", systemImage: "server.rack")
                                Text(copy.file.cache?.until ?? "").font(.caption).foregroundStyle(.secondary)
                            }
                        }.accessibilityIdentifier("openCachedFile")
                    }
                    if file.size <= Uploads.maxSize {
                        ForEach(available, id: \.client) { node in
                            Button("暂存到 \(node.name)", systemImage: "icloud.and.arrow.up") {
                                destination = node
                            }.accessibilityIdentifier("cacheToDevice")
                        }
                    } else if !available.isEmpty {
                        Text("单份暂存上限为 1 GiB。").font(.callout).foregroundStyle(.secondary)
                    }
                } header: { Text("设备间暂存") } footer: {
                    Text("暂存完成后原设备可以关机。传输由两台设备直接完成，手机可以退出。")
                }
            }
        }
    }
}

struct CacheEditor: View {
    let source: Device
    let file: Delivery
    let target: Device
    @EnvironmentObject private var fleet: Fleet
    @Environment(\.scenePhase) private var phase
    @State private var days = 1
    @State private var record: CacheRecord?
    @State private var checked = false
    @State private var sending = false
    @State private var issue: String?
    @State private var recent: SendingState?
    @State private var autoResume = false
    @State private var revision = 0
    @State private var cancelling = false

    private var permitted: Bool {
        fleet.cacheTargets(from: source).contains { $0.client == target.client }
    }

    private var canChooseRecovery: Bool {
        permitted && fleet.online[source.id]?.transferRecovery == true &&
            record?.complete != true && recent?.active != true
    }

    var body: some View {
        Form {
            Section {
                Label(file.name, systemImage: "doc").lineLimit(3)
                LabeledContent("大小", value: file.byteLabel)
                LabeledContent("发送设备", value: source.name)
                LabeledContent("保留副本", value: target.name)
                if record == nil {
                    Picker("保留时间", selection: $days) {
                        Text("1 天").tag(1)
                        Text("7 天").tag(7)
                    }.disabled(sending)
                }
                if canChooseRecovery {
                    Toggle("断线后自动续传", isOn: $autoResume)
                        .disabled(sending || !checked).accessibilityIdentifier("cacheRecovery")
                }
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("这份副本只在目标设备上向当前配对提供。目标系统账号仍能读取。文件内容和名称会传到该设备。")
                    if canChooseRecovery {
                        Text("开启后，原设备会加密保留这份文件的临时写入凭证，最长 1 小时。服务重启后也会尝试续传。")
                    }
                }
            }
            Section {
                if let record, record.complete {
                    Label("暂存完成，可以关闭原设备", systemImage: "checkmark.seal.fill")
                        .foregroundStyle(.green).accessibilityIdentifier("cacheComplete")
                    LabeledContent("保留至", value: Date(timeIntervalSince1970: record.expires)
                        .formatted(date: .abbreviated, time: .shortened))
                } else if let record {
                    VStack(alignment: .leading, spacing: 9) {
                        Text(recent?.state == "waiting" ? "等待自动续传" :
                             recent?.state == "failed" ? "传输暂停" :
                             (record.offset == record.size ? "正在校验文件" : "设备间传输中"))
                        ProgressView(value: Double(record.offset), total: Double(max(record.size, 1)))
                        Text(record.progress).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    if let recent, recent.active, let expires = recent.expires {
                        let end = Date(timeIntervalSince1970: min(expires, record.expires))
                        Label("可自动续传至 \(end.formatted(date: .omitted, time: .shortened))",
                              systemImage: "arrow.triangle.2.circlepath")
                            .font(.callout).foregroundStyle(.secondary)
                            .accessibilityIdentifier("cacheRecoveryUntil")
                    }
                    if recent?.state == "failed" {
                        Text(CopyIssue.explain(recent?.issue)).font(.callout).foregroundStyle(.secondary)
                    }
                    if recent?.active != true && permitted {
                        Button("继续暂存") { begin() }.disabled(sending)
                    }
                    Button("取消暂存", role: .destructive) { cancelling = true }.disabled(sending)
                } else if !checked || sending {
                    ProgressView(sending ? "正在准备传输…" : "核对目标设备…")
                } else if permitted {
                    Button("确认暂存 \(days) 天", systemImage: "arrow.right.circle.fill") { begin() }
                        .accessibilityIdentifier("confirmCache")
                } else {
                    Text("请确认两端在线并已授权传输。").foregroundStyle(.secondary)
                }
                if let issue {
                    Text(issue).foregroundStyle(.secondary).font(.callout)
                    Button("刷新进度") { revision += 1 }.disabled(sending)
                }
            } footer: {
                Text("确认后手机可以退出。两台设备都在线时才能传输。请等暂存完成后再关闭原设备。")
            }
        }
        .navigationTitle("设备间暂存").navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("取消后将清除未完成的副本，原文件保留。", isPresented: $cancelling, titleVisibility: .visible) {
            Button("取消暂存", role: .destructive) {
                guard let record else { return }
                Task {
                    do {
                        try await Node(target).removeCopy(record.id)
                        self.record = nil
                        recent = nil
                        autoResume = false
                        revision += 1
                    } catch { issue = CopyIssue.explain(error) }
                }
            }
            Button("返回", role: .cancel) {}
        }
        .task(id: "\(phase)-\(revision)") {
            guard phase == .active, !sending else { return }
            await monitor()
        }
    }

    @MainActor private func begin() {
        guard !sending, permitted else { return }
        let recover = canChooseRecovery && autoResume
        sending = true
        issue = nil
        revision += 1
        Task {
            defer { sending = false; revision += 1 }
            do {
                try await Node.copy(file, from: source, to: target, days: days, autoResume: recover)
                recent = SendingState(state: "sending", issue: nil)
            } catch { issue = CopyIssue.explain(error) }
        }
    }

    @MainActor private func monitor() async {
        defer { if !Task.isCancelled { checked = true } }
        while !Task.isCancelled, !sending {
            do {
                guard fleet.canReadFiles(target) else { throw NodeError.forbidden }
                let next = try await Node(target).copies().first { $0.matches(file, from: source) }
                try Task.checkCancellation()
                guard let next else { record = nil; recent = nil; return }
                record = next
                days = next.days
                if next.complete {
                    issue = nil
                    await fleet.synchronizeFiles(target, force: true)
                    return
                }
                let state: SendingState?
                do {
                    state = try await Node(source).transfer(next.id)
                } catch NodeError.response(404, _) {
                    state = nil
                }
                try Task.checkCancellation()
                recent = state
                if state?.state == "failed" || state == nil { return }
                issue = nil
                try await Task.sleep(for: .seconds(1.5))
            } catch {
                guard !Task.isCancelled else { return }
                issue = CopyIssue.explain(error)
                guard ReadRecovery.retryable(error), recent?.active == true else { return }
                try? await Task.sleep(for: .seconds(4))
            }
        }
    }
}

struct CacheList: View {
    let device: Device
    @EnvironmentObject private var fleet: Fleet
    @State private var records: [CacheRecord] = []
    @State private var issue: String?
    @State private var loaded = false
    @State private var deleting: CacheRecord?

    var body: some View {
        List {
            if let issue { Text(issue).foregroundStyle(.secondary) }
            ForEach(records) { record in
                let source = fleet.devices.first { $0.id == record.source }
                let original = source.flatMap { device in
                    fleet.deliveries[device.client]?.files.first { record.matches($0, from: device) }
                }
                let copy = fleet.deliveries[device.client]?.files.first { $0.id == record.id }
                Group {
                    if record.complete, let copy {
                        NavigationLink { DeliveryDetail(file: copy, device: device) } label: {
                            row(record, source: source)
                        }
                    } else if !record.complete, let source, let original {
                        NavigationLink { CacheEditor(source: source, file: original, target: device) } label: {
                            row(record, source: source)
                        }
                    } else { row(record, source: source) }
                }.swipeActions(allowsFullSwipe: false) {
                    Button("移除", role: .destructive) { deleting = record }
                }
            }
        }
        .overlay {
            if !loaded { ProgressView() }
            else if records.isEmpty && issue == nil {
                ContentUnavailableView("没有暂存副本", systemImage: "tray",
                    description: Text("从已登记的原设备打开文件，选择暂存到这台设备。"))
            }
        }
        .navigationTitle("管理暂存").navigationBarTitleDisplayMode(.inline)
        .task { await reload() }
        .refreshable { await reload() }
        .confirmationDialog("从 \(device.name) 移除这份副本？", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            titleVisibility: .visible, presenting: deleting) { record in
                Button("移除暂存副本", role: .destructive) {
                    Task {
                        do {
                            try await Node(device).removeCopy(record.id)
                            await reload()
                        } catch { issue = CopyIssue.explain(error) }
                    }
                }
                Button("取消", role: .cancel) {}
            }
    }

    private func row(_ record: CacheRecord, source: Device?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(record.name).font(.body.weight(.medium)).lineLimit(2)
            Text((source?.name ?? "原设备") + " · " + record.progress)
                .font(.caption).foregroundStyle(.secondary)
            Text((record.complete ? "保留至 " : "未完成，续传截止 ") +
                 Date(timeIntervalSince1970: record.expires).formatted(date: .abbreviated, time: .shortened))
                .font(.caption).foregroundStyle(record.complete ? Color.green : Color.orange)
        }.padding(.vertical, 3)
    }

    @MainActor private func reload() async {
        defer { loaded = true }
        do {
            guard fleet.canReadFiles(device) else { throw NodeError.forbidden }
            let latest = try await Node(device).copies()
            try Task.checkCancellation()
            records = latest
            issue = nil
            await fleet.synchronizeFiles(device, force: true)
        } catch { if !Task.isCancelled { issue = CopyIssue.explain(error) } }
    }
}
