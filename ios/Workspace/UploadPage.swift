import SwiftUI
import UniformTypeIdentifiers

private func uploadProgress(sent: Int64, total: Int64) -> String {
    guard sent < total else { return "已传完，等待校验" }
    let remaining = total - sent
    let bytes = ByteCountFormatter.string(fromByteCount: sent, countStyle: .file)
    let left = remaining < 1000 ? "\(remaining) 字节" : ByteCountFormatter.string(fromByteCount: remaining, countStyle: .file)
    return "已传 \(bytes)，剩余 \(left)"
}

extension Fleet {
    func canManageUploads(_ device: Device) -> Bool {
        canReadFiles(device) && devices.contains { $0.samePairing(as: device) && $0.grants.contains("upload") }
            && online[device.id]?.pendingUploads == true && online[device.id]?.grants.contains("upload") == true
    }
}

struct UploadPage: View {
    let draft: UploadDraft
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var cursor: UploadCursor?
    @State private var bytes: Int64 = 0
    @State private var failure: String?
    @State private var operation: Task<Void, Never>?
    @State private var removing = false
    @State private var confirmRemoval = false

    init(draft: UploadDraft) {
        self.draft = draft
        _name = State(initialValue: draft.name)
        _cursor = State(initialValue: draft.resuming)
        _bytes = State(initialValue: draft.resuming?.offer?.size ?? 0)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Label(draft.device.name, systemImage: draft.device.icon)
                    LabeledContent("配对标识末六位", value: draft.device.pairedPhoneSuffix)
                    if draft.resuming != nil, case .file(let url) = draft.source {
                        LabeledContent("已选择", value: url.lastPathComponent)
                    }
                    TextField("文件名", text: $name)
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                        .disabled(operation != nil || cursor != nil)
                } header: { Text("发送至") } footer: {
                    Text("文件会出现在目标设备的交付目录，所有获得该设备文件读取权限的配对都能看到它。不会覆盖已有文件。")
                }
                Section {
                    if let cursor {
                        if cursor.complete {
                            Label("文件已送达并通过校验", systemImage: "checkmark.seal.fill").foregroundStyle(.green)
                        } else {
                            ProgressView(value: bytes == 0 ? 1 : Double(cursor.offset) / Double(bytes))
                            Text(uploadProgress(sent: cursor.offset, total: bytes))
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    } else if operation != nil { ProgressView("正在检查文件…") }
                    if let failure { Text(failure).foregroundStyle(.secondary).font(.callout) }
                    if let operation {
                        Button("暂停") { operation.cancel() }
                    } else if cursor?.complete != true {
                        Button(cursor == nil ? "确认发送" : "继续发送") { start() }
                            .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || removing)
                        if cursor != nil {
                            Button("放弃未完成的上传", role: .destructive) {
                                confirmRemoval = true
                            }.disabled(removing)
                        }
                    }
                } footer: {
                    if let cursor, !cursor.complete {
                        if cursor.revision != nil {
                            Text("暂存至最后一次上传后 24 小时。可在「成果文件」的「未完成的上传」中查看进度。续传时会核对原文件。")
                        } else {
                            Text("关闭后，24 小时内重新选择同一文件和目标设备即可续传。")
                        }
                    }
                }
            }
            .navigationTitle("发送文件").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Button(cursor?.complete == true ? "完成" : "关闭") { dismiss() }.disabled(removing)
            }
        }
        .alert("放弃上传？", isPresented: $confirmRemoval, presenting: cursor) { selected in
            Button("放弃上传", role: .destructive) { Task { await discard(selected) } }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("将移除 \(draft.device.name) 上「\(name)」的上传进度。原文件不受影响。")
        }
        .onDisappear { operation?.cancel() }
    }

    @MainActor private func start() {
        guard operation == nil else { return }
        failure = nil
        operation = Task {
            defer { operation = nil }
            do {
                try await Uploads.send(draft.source, name: name, device: draft.device, resuming: cursor) { state, total in
                    await MainActor.run { cursor = state; bytes = total }
                }
            } catch {
                if !Task.isCancelled {
                    if case NodeError.response(409, "name_taken") = error, draft.resuming == nil { cursor = nil }
                    failure = TransferError.explain(error)
                }
            }
        }
    }

    @MainActor private func discard(_ transfer: UploadCursor) async {
        guard !removing, operation == nil, cursor == transfer else { return }
        removing = true
        defer { removing = false }
        do {
            try await Node(draft.device).delete(transfer.path)
            dismiss()
        } catch { failure = TransferError.explain(error) }
    }
}

struct PendingUploadsPage: View {
    let device: Device
    @EnvironmentObject private var fleet: Fleet
    @Environment(\.scenePhase) private var scenePhase
    @State private var items: [PendingUpload] = []
    @State private var loading = true
    @State private var busy = false
    @State private var failure: String?
    @State private var selection: PendingUpload?
    @State private var importing = false
    @State private var draft: UploadDraft?
    @State private var action: Action?
    @State private var requestID = UUID()

    private var permitted: Bool { fleet.canManageUploads(device) }
    private enum Action {
        case discard(PendingUpload), finish(PendingUpload)
        var file: PendingUpload {
            switch self { case .discard(let item), .finish(let item): item }
        }
        var title: String {
            switch self { case .discard: "放弃上传？"; case .finish: "确认交付？" }
        }
    }

    var body: some View {
        List {
            if permitted {
                Section {
                    Label(device.name, systemImage: device.icon)
                    LabeledContent("配对标识末六位", value: device.pairedPhoneSuffix)
                        .foregroundStyle(.secondary)
                } footer: {
                    Text("仅显示这台手机发往此设备的上传。刷新不会延长保留时间。")
                }
                if let failure {
                    Section {
                        Label(failure, systemImage: "exclamationmark.triangle").font(.callout)
                        Button("刷新列表") { Task { await reload() } }
                    }
                }
                if loading || busy {
                    ProgressView(busy ? "正在处理…" : "正在查询…")
                } else if items.isEmpty && failure == nil {
                    ContentUnavailableView("没有未完成的上传", systemImage: "checkmark.circle")
                }
                ForEach(items) { item in
                    Section {
                        details(item)
                        if let offset = item.offset {
                            if offset == item.size {
                                Button("校验并交付") { action = .finish(item) }
                            } else {
                                Button("选择原文件续传") { selection = item; importing = true }
                            }
                        }
                        Button("放弃上传", role: .destructive) { action = .discard(item) }
                            .accessibilityLabel("放弃上传 \(item.name)")
                    }
                    .disabled(busy || loading)
                }
            } else {
                ContentUnavailableView("无法查询上传", systemImage: "lock",
                                       description: Text("请检查设备连接和文件读写权限。"))
            }
        }
        .navigationTitle("未完成的上传").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Button("刷新", systemImage: "arrow.clockwise") { Task { await reload() } }
                .disabled(!permitted || busy || loading)
        }
        .refreshable { await reload() }
        .task(id: permitted) {
            if permitted { await reload() }
            else { requestID = UUID(); items = []; draft = nil; selection = nil; action = nil; importing = false }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active && action == nil && draft == nil && !importing { Task { await reload() } }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item]) { result in
            defer { selection = nil }
            guard permitted, let selection, items.contains(selection), let cursor = selection.cursor else { return }
            do { draft = UploadDraft(url: try result.get(), device: device, resuming: cursor) }
            catch { failure = TransferError.explain(error) }
        }
        .sheet(item: $draft, onDismiss: { Task { await refreshFiles() } }) { UploadPage(draft: $0) }
        .alert(action?.title ?? "", isPresented: Binding(get: { action != nil }, set: { if !$0 { action = nil } }),
               presenting: action) { selected in
            switch selected {
            case .discard: Button("确认放弃", role: .destructive) { Task { await apply(selected) } }
            case .finish: Button("确认交付") { Task { await apply(selected) } }
            }
            Button("取消", role: .cancel) {}
        } message: { selected in
            switch selected {
            case .discard(let item):
                Text("将移除 \(device.name) 上「\(item.name)」的上传进度。原文件不受影响。")
            case .finish(let item):
                Text("\(device.name) 已收到「\(item.name)」的全部数据。校验通过后，有文件读取权限的配对都能看到它。")
            }
        }
    }

    private func details(_ item: PendingUpload) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(item.name).font(.headline)
            if let offset = item.offset {
                ProgressView(value: item.size == 0 ? 1 : Double(offset) / Double(item.size))
                Text(uploadProgress(sent: offset, total: item.size))
                    .font(.subheadline.monospacedDigit())
            } else {
                Text("暂存文件丢失或已损坏，请放弃后重新发送。").font(.callout)
            }
            Text("SHA-256  \(item.sha256.prefix(12))…").font(.caption.monospaced())
            Text("过期时间 \(Date(timeIntervalSince1970: item.expires).formatted(date: .abbreviated, time: .shortened))")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(.vertical, 4)
    }

    @MainActor private func reload(keeping message: String? = nil) async {
        guard permitted, !busy else { return }
        let request = UUID()
        requestID = request
        loading = true
        failure = message
        defer { if request == requestID { loading = false } }
        do {
            let latest = try await Node(device).pendingUploads()
            guard requestID == request, permitted else { return }
            items = latest
        } catch {
            guard requestID == request else { return }
            items = []
            failure = TransferError.explain(error)
        }
    }

    @MainActor private func apply(_ action: Action) async {
        guard permitted, !busy, !loading, items.contains(action.file) else { return }
        busy = true
        var message: String?
        do {
            let node = try Node(device)
            switch action {
            case .discard(let item): try await node.delete(item.path)
            case .finish(let item):
                guard let cursor = item.cursor else { throw NodeError.reply }
                _ = try await node.finishUpload(cursor)
            }
        } catch { message = TransferError.explain(error) }
        busy = false
        await refreshFiles(keeping: message)
    }

    @MainActor private func refreshFiles(keeping message: String? = nil) async {
        guard permitted else { return }
        await reload(keeping: message)
        await fleet.synchronizeFiles(device, force: true)
    }
}
