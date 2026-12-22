import QuickLook
import SwiftUI
import UniformTypeIdentifiers

struct DeliveryPage: View {
    let device: Device
    @State private var files: [Delivery] = []
    @State private var fetching = true
    @State private var failure: String?
    @State private var query = ""
    @State private var importing = false
    @State private var draft: UploadDraft?

    private var filtered: [Delivery] {
        query.isEmpty ? files : files.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        List {
            if let failure {
                Section {
                    Label(failure, systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(.secondary)
                    Button("重新加载") { Task { await reload() } }
                }
            }
            if !filtered.isEmpty {
                Section {
                    ForEach(filtered) { file in
                        NavigationLink {
                            DeliveryDetail(file: file, device: device)
                        } label: {
                            HStack(spacing: 14) {
                                FileBadge(file: file)
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(file.name).font(.body.weight(.medium)).lineLimit(2)
                                    HStack(spacing: 6) {
                                        Text(file.byteLabel)
                                        Text("·")
                                        Text(Date(timeIntervalSince1970: file.modified), style: .relative)
                                    }.font(.caption).foregroundStyle(.secondary)
                                }
                            }.padding(.vertical, 4)
                        }
                    }
                } header: { Text(device.name) }
            }
        }
        .overlay {
            if files.isEmpty && fetching { ProgressView("读取文件…") }
            else if files.isEmpty && failure == nil {
                ContentUnavailableView("还没有成果", systemImage: "tray",
                                       description: Text("将成品放入这台设备的 deliveries 目录，再下拉刷新。"))
            } else if !query.isEmpty && filtered.isEmpty { ContentUnavailableView.search(text: query) }
        }
        .navigationTitle("成果文件").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if device.grants.contains("upload") {
                Button("上传文件", systemImage: "square.and.arrow.up") { importing = true }
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item]) { result in
            do { draft = UploadDraft(url: try result.get(), device: device) }
            catch { failure = error.localizedDescription }
        }
        .sheet(item: $draft, onDismiss: { Task { await reload() } }) { UploadPage(draft: $0) }
        .searchable(text: $query, prompt: "搜索文件名")
        .refreshable { await reload() }
        .task { await reload() }
    }

    @MainActor private func reload() async {
        fetching = true
        defer { fetching = false }
        do {
            files = try await Node(device).deliveries()
            failure = nil
        } catch {
            if !Task.isCancelled { failure = TransferError.explain(error) }
            if case NodeError.unauthorized = error { files = []; await Downloads.shared.clear(device) }
        }
    }
}

private struct FileBadge: View {
    let file: Delivery
    var symbol: String {
        let ext = (file.name as NSString).pathExtension
        guard let type = UTType(filenameExtension: ext) else { return "doc" }
        if type.conforms(to: .image) { return "photo" }
        if type.conforms(to: .pdf) { return "doc.richtext" }
        if type.conforms(to: .movie) { return "film" }
        if type.conforms(to: .audio) { return "waveform" }
        if type.conforms(to: .archive) { return "doc.zipper" }
        if type.conforms(to: .sourceCode) { return "chevron.left.forwardslash.chevron.right" }
        return "doc.text"
    }
    var body: some View {
        Image(systemName: symbol).font(.title3.weight(.medium)).foregroundStyle(.tint)
            .frame(width: 44, height: 48).background(.tint.opacity(0.1), in: .rect(cornerRadius: 11))
            .accessibilityHidden(true)
    }
}

private struct DeliveryDetail: View {
    let file: Delivery
    let device: Device
    @EnvironmentObject private var fleet: Fleet
    @State private var forwarding: UploadDraft?
    private var destinations: [Device] {
        fleet.devices.filter {
            $0.id != device.id && $0.grants.contains("files") && $0.grants.contains("upload")
        }
    }
    @State private var completed: URL?
    @State private var preview: URL?
    @State private var received: Int64 = 0
    @State private var transfer: Task<Void, Never>?
    @State private var failure: String?

    var body: some View {
        List {
            Section {
                HStack(spacing: 12) {
                    FileBadge(file: file)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(file.name).font(.headline).textSelection(.enabled)
                        Text(file.byteLabel).foregroundStyle(.secondary).font(.subheadline)
                    }
                }.padding(.vertical, 6)
                if let completed {
                    Label("文件已校验", systemImage: "checkmark.seal.fill").foregroundStyle(.green)
                    if QLPreviewController.canPreview(completed as NSURL) {
                        Button("预览", systemImage: "eye") { preview = completed }
                    }
                    ShareLink(item: completed) { Label("分享或存储到文件", systemImage: "square.and.arrow.up") }
                    if !destinations.isEmpty {
                        Menu {
                            ForEach(destinations) { target in
                                Button(target.name, systemImage: target.icon) {
                                    forwarding = UploadDraft(url: completed, device: target)
                                }
                            }
                        } label: { Label("转发到其他设备", systemImage: "arrowshape.turn.up.right") }
                    }
                } else {
                    if received > 0 || transfer != nil {
                        VStack(alignment: .leading, spacing: 8) {
                            ProgressView(value: Double(received), total: Double(max(file.size, 1)))
                            Text("\(ByteCountFormatter.string(fromByteCount: received, countStyle: .file)) / \(file.byteLabel)")
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                    if let failure { Text(failure).font(.callout).foregroundStyle(.secondary) }
                    if let transfer {
                        Button("暂停", systemImage: "pause.circle") { transfer.cancel() }
                    } else {
                        Button(received > 0 ? "继续下载" : "下载到本机", systemImage: "arrow.down.circle") { start() }
                    }
                }
            } footer: {
                Text("下载的文件保存在临时缓存中。需要长期保留时，请选择「分享或存储到文件」。")
            }
            Section("文件信息") {
                LabeledContent("来源设备", value: device.name)
                LabeledContent("修改时间") {
                    Text(Date(timeIntervalSince1970: file.modified), format: .dateTime.year().month().day().hour().minute())
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("SHA-256")
                    Text(file.sha256).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
        }
        .navigationTitle("文件详情").navigationBarTitleDisplayMode(.inline)
        .quickLookPreview($preview)
        .sheet(item: $forwarding) { UploadPage(draft: $0) }
        .task {
            received = (try? await Downloads.shared.partialSize(file, device: device)) ?? 0
            if file.size <= 2 * Downloads.chunkSize && transfer == nil && completed == nil && !Task.isCancelled { start() }
        }
        .onDisappear { transfer?.cancel() }
    }

    @MainActor private func start() {
        guard transfer == nil else { return }
        failure = nil
        transfer = Task {
            defer { transfer = nil }
            do {
                completed = try await Downloads.shared.fetch(file, device: device) { count in
                    await MainActor.run { received = count }
                }
            } catch {
                received = (try? await Downloads.shared.partialSize(file, device: device)) ?? 0
                if !Task.isCancelled { failure = TransferError.explain(error) }
            }
        }
    }
}
