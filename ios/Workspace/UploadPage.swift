import SwiftUI

struct UploadPage: View {
    let draft: UploadDraft
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var cursor: UploadCursor?
    @State private var bytes: Int64 = 0
    @State private var failure: String?
    @State private var operation: Task<Void, Never>?
    @State private var removing = false

    init(draft: UploadDraft) {
        self.draft = draft
        _name = State(initialValue: draft.name)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Label(draft.device.name, systemImage: draft.device.icon)
                    if case .answer = draft.source {
                        LabeledContent("配对标识末六位", value: draft.device.pairedPhoneSuffix)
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
                            ProgressView(value: Double(cursor.offset), total: Double(max(bytes, 1)))
                            HStack {
                                Text(ByteCountFormatter.string(fromByteCount: cursor.offset, countStyle: .file))
                                Text("/")
                                Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                            }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    } else if operation != nil { ProgressView("正在检查文件…") }
                    if let failure { Text(failure).foregroundStyle(.secondary).font(.callout) }
                    if let operation {
                        Button("暂停") { operation.cancel() }
                    } else if cursor?.complete != true {
                        Button(cursor == nil ? "确认发送" : "继续发送") { start() }
                            .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || removing)
                        if let cursor {
                            Button("放弃未完成的上传", role: .destructive) {
                                Task { await discard(cursor) }
                            }.disabled(removing)
                        }
                    }
                } footer: {
                    if cursor?.complete == false {
                        Text("关闭后，24 小时内重新选择同一文件和目标设备即可续传。")
                    }
                }
            }
            .navigationTitle("发送文件").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Button(cursor?.complete == true ? "完成" : "关闭") { dismiss() }.disabled(removing)
            }
        }
        .onDisappear { operation?.cancel() }
    }

    @MainActor private func start() {
        guard operation == nil else { return }
        failure = nil
        operation = Task {
            defer { operation = nil }
            do {
                try await Uploads.send(draft.source, name: name, device: draft.device) { state, total in
                    await MainActor.run { cursor = state; bytes = total }
                }
            } catch {
                if !Task.isCancelled {
                    if case NodeError.response(409, "name_taken") = error { cursor = nil }
                    failure = TransferError.explain(error)
                }
            }
        }
    }

    @MainActor private func discard(_ transfer: UploadCursor) async {
        removing = true
        defer { removing = false }
        do {
            try await Node(draft.device).delete("uploads/" + transfer.id)
            dismiss()
        } catch NodeError.response(404, _) {
            dismiss()
        } catch { failure = TransferError.explain(error) }
    }
}
