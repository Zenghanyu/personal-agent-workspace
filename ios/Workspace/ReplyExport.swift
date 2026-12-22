import SwiftUI
import UniformTypeIdentifiers

/// Only the public answer can become a document. Never interpret model text as a path.
struct ReplyDocument: FileDocument {
    enum Format: String, CaseIterable {
        case text = "txt", markdown = "md"

        var type: UTType {
            switch self {
            case .text: .plainText
            case .markdown: UTType(filenameExtension: "md") ??
                UTType(importedAs: "net.daringfireball.markdown", conformingTo: .plainText)
            }
        }
    }

    static var readableContentTypes: [UTType] { Format.allCases.map(\.type) }
    let bytes: Data

    init(full: WorkItem, selected: WorkItem) throws {
        // The activity feed may carry only the first 128 Unicode code points.
        func same(_ body: String, _ shown: String) -> Bool {
            body.utf8.elementsEqual(shown.utf8) ||
                body.unicodeScalars.prefix(128).elementsEqual(shown.unicodeScalars)
        }
        guard selected.state == "completed", full.state == "completed",
              full.id == selected.id, full.thread == selected.thread, full.action == selected.action,
              full.project == selected.project, full.ref == selected.ref, full.created == selected.created,
              full.updated == selected.updated, full.mode == selected.mode,
              same(full.prompt, selected.prompt), let answer = full.result, let shown = selected.result,
              !shown.isEmpty, same(answer, shown), full.error == nil
        else { throw NodeError.reply }
        bytes = Data(answer.utf8)
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents, String(data: data, encoding: .utf8) != nil
        else { throw CocoaError(.fileReadCorruptFile) }
        bytes = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: bytes)
    }

    static func filename(at time: Double, format: Format, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "Workspace-" + formatter.string(from: Date(timeIntervalSince1970: time)) + "." + format.rawValue
    }
}

extension Fleet {
    func canExport(_ job: LocatedJob) -> Bool {
        let source = job.device
        guard let current = devices.first(where: {
            $0.client == source.client && $0.id == source.id && $0.address == source.address
        }), let status = online[current.id], status.id == source.id,
           job.item.state == "completed", job.item.result?.isEmpty == false else { return false }
        return job.item.readable(with: current.grants) && job.item.readable(with: status.grants)
    }

    var answerDestinations: [Device] {
        let required = Set(["files", "upload"])
        return devices.filter { device in
            guard let status = online[device.id], status.id == device.id else { return false }
            return required.isSubset(of: device.grants) && required.isSubset(of: status.grants)
        }
    }
}

struct ReplyExportButton: View {
    let job: LocatedJob
    var compact = false
    @State private var showing = false

    var body: some View {
        if job.item.state == "completed", job.item.result?.isEmpty == false {
            Button { showing = true } label: {
                if compact {
                    Image(systemName: "square.and.arrow.up")
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                } else {
                    Label("导出答复", systemImage: "square.and.arrow.up").font(.subheadline)
                }
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("导出答复")
            .accessibilityIdentifier("exportReply")
            .sheet(isPresented: $showing) {
                ReplyExportPage(job: job)
                    .foregroundStyle(.primary)
                    .buttonStyle(.automatic)
                    .tint(.indigo)
            }
        }
    }
}

private struct ReplyExportPage: View {
    let job: LocatedJob
    @EnvironmentObject private var fleet: Fleet
    @Environment(\.dismiss) private var dismiss
    @State private var format = ReplyDocument.Format.text
    @State private var document: ReplyDocument?
    @State private var saving = false
    @State private var forwarding: UploadDraft?
    @State private var previewing = false
    @State private var message: String?
    @State private var retry = 0

    private var name: String { ReplyDocument.filename(at: job.item.updated, format: format) }

    var body: some View {
        NavigationStack {
            Form {
                if !fleet.canExport(job) {
                    Label("原设备离线或已撤回权限。请重新连接后再试。", systemImage: "lock")
                } else if let document {
                    actions(document)
                } else if let message {
                    Text(message)
                    Button("重新读取") { retry += 1 }
                } else {
                    ProgressView("正在核对完整答复…")
                }
            }
            .navigationTitle("导出答复").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
            .navigationDestination(isPresented: $previewing) {
                if fleet.canExport(job), let document {
                    ScrollView {
                        Text(verbatim: String(decoding: document.bytes, as: UTF8.self))
                            .textSelection(.enabled).lineSpacing(4).privacySensitive()
                            .frame(maxWidth: .infinity, alignment: .leading).padding()
                            .accessibilityIdentifier("fullExportText")
                    }.navigationTitle("答复原文").navigationBarTitleDisplayMode(.inline)
                }
            }
        }
        .task(id: retry) { await load() }
        .onChange(of: fleet.canExport(job)) { _, allowed in
            if !allowed {
                document = nil
                previewing = false
                saving = false
                forwarding = nil
                message = "请重新读取答复。"
            }
        }
        .onChange(of: format) { _, _ in message = nil }
        .fileExporter(isPresented: $saving, document: document, contentType: format.type,
                      defaultFilename: name) { result in
            switch result {
            case .success: message = "已存储到「文件」。"
            case .failure: message = "未能保存，请检查目标位置后重试。"
            }
        }
        .sheet(item: $forwarding) { draft in
            if fleet.canExport(job), fleet.answerDestinations.contains(where: {
                $0.client == draft.device.client && $0.id == draft.device.id && $0.address == draft.device.address
            }) {
                UploadPage(draft: draft)
            } else {
                ContentUnavailableView("无法发送", systemImage: "lock", description: Text("请重新核对设备和文件权限。"))
            }
        }
    }

    @ViewBuilder private func actions(_ document: ReplyDocument) -> some View {
        Section {
            HStack {
                Label(job.device.name, systemImage: job.device.icon).font(.subheadline)
                Spacer()
                Button("核对全文") { previewing = true }
                    .font(.subheadline).buttonStyle(.borderless).foregroundStyle(.tint)
                    .accessibilityIdentifier("inspectExport")
            }
            Text(verbatim: String(decoding: document.bytes, as: UTF8.self))
                .lineLimit(5).font(.callout).privacySensitive()
                .accessibilityIdentifier("exportAnswerPreview")
            HStack {
                Text(name).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text(ByteCountFormatter.string(fromByteCount: Int64(document.bytes.count), countStyle: .file))
            }.font(.caption).foregroundStyle(.secondary)
            Picker("文件格式", selection: $format) {
                Text("纯文本 TXT").tag(ReplyDocument.Format.text)
                Text("Markdown").tag(ReplyDocument.Format.markdown)
            }.pickerStyle(.segmented)
        } footer: {
            Text("仅导出这一条答复的完整原文，不包含提问、任务记录和附件。")
        }
        Section {
            Button { saving = true } label: { Label("存储到「文件」", systemImage: "folder") }
                .foregroundStyle(.tint)
                .accessibilityIdentifier("saveReply")
            if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
        }
        if !fleet.answerDestinations.isEmpty {
            Section {
                ForEach(fleet.answerDestinations) { device in
                    Button {
                        forwarding = UploadDraft(answer: document.bytes, name: name, device: device)
                    } label: {
                        HStack {
                            Label(device.name, systemImage: device.icon).foregroundStyle(.tint)
                            Spacer()
                            Text(device.label + " · " + device.pairedPhoneSuffix)
                                .font(.caption).foregroundStyle(.secondary)
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                        }
                    }.accessibilityIdentifier("forwardReply")
                }
            } header: { Text("发送到设备") } footer: {
                Text("只列出已允许上传的在线设备。下一步核对文件名和可见范围后再发送。")
            }
        }
    }

    private func load() async {
        guard fleet.canExport(job) else { message = "请重新读取答复。"; return }
        message = nil
        do {
            let full = try await Node(job.device).job(job.item.id)
            guard !Task.isCancelled, fleet.canExport(job) else { return }
            document = try ReplyDocument(full: full, selected: job.item)
        } catch {
            if !Task.isCancelled { message = "未能核对原设备上的完整答复。请检查连接和任务权限。" }
        }
    }
}
