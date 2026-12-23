import QuickLook
import SwiftUI
import UniformTypeIdentifiers

struct DeliveryPage: View {
    let device: Device
    @EnvironmentObject private var fleet: Fleet
    private var permitted: Bool { fleet.canReadFiles(device) }
    private var catalog: DeliveryCatalog? { permitted ? fleet.deliveries[device.client] : nil }
    private var files: [Delivery] { catalog?.files ?? [] }
    private var issue: String? { failure ?? fleet.fileIssues[device.client] ?? fleet.errors[device.id] }
    @State private var fetching = true
    @State private var failure: String?
    @State private var query = ""
    @State private var importing = false
    @State private var draft: UploadDraft?

    private var filtered: [Delivery] {
        query.isEmpty ? files : files.filter {
            $0.name.localizedCaseInsensitiveContains(query) || $0.origin?.localizedCaseInsensitiveContains(query) == true
        }
    }

    var body: some View {
        List {
            if permitted, let issue {
                Section {
                    Label(issue, systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(.secondary)
                    if let catalog {
                        Text("显示上次同步的列表 · \(catalog.checked.formatted(date: .abbreviated, time: .shortened))")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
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
                                    if let source = file.origin {
                                        Text(source).font(.caption).foregroundStyle(.indigo).lineLimit(1)
                                    }
                                    if let cache = file.cache {
                                        Label(cache.until, systemImage: "clock").font(.caption).foregroundStyle(.indigo)
                                    }
                                    HStack(spacing: 6) {
                                        Text(file.byteLabel)
                                        Text("·")
                                        Text(Date(timeIntervalSince1970: file.published ?? file.modified), style: .relative)
                                    }.font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                LocalCopyMark(file: file, device: device)
                            }.padding(.vertical, 4)
                        }
                    }
                } header: { Text(device.name) }
            }
        }
        .overlay {
            if !permitted { ContentUnavailableView("文件权限已撤销", systemImage: "lock") }
            else if files.isEmpty && fetching && issue == nil { ProgressView("读取文件…") }
            else if files.isEmpty && issue == nil {
                ContentUnavailableView("还没有成果", systemImage: "tray",
                                       description: Text("下拉刷新文件。"))
            } else if !query.isEmpty && !files.isEmpty && filtered.isEmpty { ContentUnavailableView.search(text: query) }
        }
        .navigationTitle("成果文件").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if fleet.canManageUploads(device) {
                NavigationLink { PendingUploadsPage(device: device) } label: {
                    Label("未完成的上传", systemImage: "arrow.up.circle")
                }.accessibilityIdentifier("pendingUploads")
            }
            if permitted, fleet.online[device.id]?.cacheReceiver == true {
                NavigationLink { CacheList(device: device) } label: {
                    Label("管理暂存", systemImage: "clock.arrow.circlepath")
                }
            }
            if permitted && device.grants.contains("upload") {
                Button("上传文件", systemImage: "square.and.arrow.up") { importing = true }
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item]) { result in
            do { draft = UploadDraft(url: try result.get(), device: device) }
            catch { failure = error.localizedDescription }
        }
        .sheet(item: $draft, onDismiss: { Task { await reload() } }) { UploadPage(draft: $0) }
        .searchable(text: $query, prompt: "搜索文件、项目或工具")
        .refreshable { await reload() }
        .task { await reload() }
    }

    @MainActor private func reload() async {
        fetching = true
        defer { fetching = false }
        failure = nil
        await fleet.restoreFiles(device)
        await fleet.synchronizeFiles(device, force: true)
    }
}

private struct LocalCopyMark: View {
    let file: Delivery
    let device: Device
    @State private var local = false
    var body: some View {
        ZStack {
            if local {
                Image(systemName: "arrow.down.circle.fill").foregroundStyle(.tint)
                    .accessibilityLabel("已下载到本机")
            }
        }.task(id: file.id) {
            local = await Downloads.shared.downloaded(file, device: device)
        }
    }
}

struct FileBadge: View {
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

struct DeliveryDetail: View {
    let file: Delivery
    let device: Device
    @EnvironmentObject private var fleet: Fleet

    var body: some View {
        if !fleet.canReadFiles(device) || (file.job != nil && !fleet.devices.contains {
            $0.client == device.client && $0.hasTaskFileGrants
        }) {
            ContentUnavailableView("文件权限已撤销", systemImage: "lock")
        } else if let list = fleet.deliveries[device.client], !list.files.contains(where: { $0.id == file.id }) {
            ContentUnavailableView("该版本已移除", systemImage: "doc.badge.ellipsis",
                                   description: Text("返回成果文件，查看此设备当前提供的内容。"))
        } else {
            VerifiedDelivery(file: file, device: device).id(file.id)
        }
    }
}

private struct VerifiedDelivery: View {
    let file: Delivery
    let device: Device
    @EnvironmentObject private var fleet: Fleet
    @State private var forwarding: UploadDraft?
    @State private var caching: Device?
    private var destinations: [Device] {
        fleet.devices.filter {
            $0.id != device.id && $0.grants.contains("files") && $0.grants.contains("upload")
        }
    }
    @State private var completed: URL?
    @State private var preview: URL?
    @State private var showingText = false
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
                    if ["md", "markdown"].contains(completed.pathExtension.lowercased()), file.size <= 262_144 {
                        Button("预览", systemImage: "eye") { showingText = true }
                    } else if QLPreviewController.canPreview(completed as NSURL) {
                        Button("预览", systemImage: "eye") { preview = completed }
                    }
                    ShareLink(item: completed) { Label("分享或存储到文件", systemImage: "square.and.arrow.up") }
                    if PhotoExport.supports(file.name) {
                        SaveDeliveryPhoto(url: completed, file: file)
                    }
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
                Text("下载仅临时保存，请及时存入「文件」。")
            }
            CacheSection(device: device, file: file, destination: $caching)
            Section("文件信息") {
                LabeledContent("来源设备", value: device.name)
                if let job = file.job, let project = file.project, let tool = file.tool {
                    LabeledContent("项目", value: project)
                        .accessibilityIdentifier("deliveryProject")
                    LabeledContent("执行工具", value: tool)
                        .accessibilityIdentifier("deliveryTool")
                    LabeledContent("来源任务", value: String(job.prefix(8)))
                    if let date = file.published {
                        LabeledContent("交付时间") {
                            Text(Date(timeIntervalSince1970: date), format: .dateTime.year().month().day().hour().minute())
                        }
                    }
                }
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
        .sheet(isPresented: $showingText) {
            if let completed { MarkdownSource(url: completed) }
        }
        .sheet(item: $forwarding) { UploadPage(draft: $0) }
        .sheet(item: $caching) { chosen in
            NavigationStack {
                CacheEditor(source: device, file: file, target: chosen)
                    .toolbar { ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") { caching = nil }
                    } }
            }
        }
        .task {
            received = (try? await Downloads.shared.partialSize(file, device: device)) ?? 0
            let local = await Downloads.shared.downloaded(file, device: device)
            let hasReplica = !fleet.replicas(file, from: device).isEmpty
            let available = fleet.online[device.id] != nil || !hasReplica
            if (local || (available && file.size <= 2 * Downloads.chunkSize)) &&
                transfer == nil && completed == nil && !Task.isCancelled { start() }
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
                switch error {
                case NodeError.unauthorized, NodeError.forbidden:
                    await fleet.invalidateFiles(device)
                    return
                default: break
                }
                received = (try? await Downloads.shared.partialSize(file, device: device)) ?? 0
                if !Task.isCancelled { failure = TransferError.explain(error) }
            }
        }
    }
}

private struct MarkdownSource: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    @State private var source: String?
    @State private var failed = false

    var body: some View {
        NavigationStack {
            Group {
                if let source {
                    if source.isEmpty {
                        ContentUnavailableView("文件为空", systemImage: "doc")
                    } else {
                        ScrollView {
                            Text(verbatim: source).font(.system(.body, design: .monospaced))
                                .textSelection(.enabled).lineSpacing(5)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(20)
                                .accessibilityIdentifier("markdownSource")
                        }
                    }
                } else if failed {
                    ContentUnavailableView("无法读取 UTF-8 文本", systemImage: "doc.badge.ellipsis",
                        description: Text("请存入「文件」后打开。"))
                } else { ProgressView() }
            }
            .navigationTitle(url.lastPathComponent).navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("关闭") { dismiss() } }
            .task(id: url) {
                do { source = try String(contentsOf: url, encoding: .utf8) }
                catch { failed = true }
            }
        }
    }
}
