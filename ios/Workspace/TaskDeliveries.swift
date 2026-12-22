import SwiftUI

private let taskGrants: Set<String> = ["files", "resume", "sessions"]

extension Device {
    var hasTaskFileGrants: Bool { taskGrants.isSubset(of: grants) }
}

extension DeviceStatus {
    var hasTaskFileGrants: Bool { taskGrants.isSubset(of: grants) }
}

extension Fleet {
    func supportsTaskFiles(on device: Device) -> Bool {
        guard let status = online[device.id], status.taskFiles == true else { return false }
        return status.hasTaskFileGrants && device.hasTaskFileGrants && canReadFiles(device)
    }
}

extension DeliveryCatalog {
    func outputs(of item: WorkItem, tool: String? = nil) -> [Delivery] {
        guard item.publishedFiles, let project = item.project else { return [] }
        return files.filter { $0.job == item.id && $0.project == project && (tool == nil || $0.tool == tool) }
    }
}

struct DeliveryConsent: View {
    var body: some View {
        Label("本次任务生成的成品可交付到这台手机。", systemImage: "tray.and.arrow.down")
            .font(.footnote).foregroundStyle(.secondary).padding(.vertical, 4)
    }
}

struct TaskDeliveries: View {
    @EnvironmentObject private var fleet: Fleet
    let item: WorkItem
    let device: Device
    var tool: String? = nil
    @State private var opened: Delivery?
    @State private var working = false
    @State private var checked = false

    private var allowed: Bool {
        fleet.canReadFiles(device) && fleet.devices.contains { $0.client == device.client && $0.hasTaskFileGrants }
    }
    private var files: [Delivery] {
        guard allowed, let index = fleet.deliveries[device.client] else { return [] }
        return index.outputs(of: item, tool: tool)
    }

    var body: some View {
        if item.state == "completed", item.action == "resume" {
            if item.output == "unavailable" {
                Label("任务已完成，设备未能提供交付目录。", systemImage: "tray")
                    .font(.footnote).foregroundStyle(.secondary)
            } else if item.publishedFiles {
                VStack(alignment: .leading, spacing: 8) {
                    if !allowed {
                        Label("当前配对没有查看任务成品的权限", systemImage: "lock")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else {
                        ForEach(files) { file in
                            Button { opened = file } label: {
                                HStack(spacing: 12) {
                                    FileBadge(file: file)
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(file.name).font(.subheadline.weight(.medium)).lineLimit(2)
                                        Text([file.origin, file.byteLabel].compactMap { $0 }.joined(separator: " · "))
                                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.secondary)
                                }.multilineTextAlignment(.leading).padding(12)
                                    .background(.background.secondary, in: RoundedRectangle(cornerRadius: 14))
                            }.buttonStyle(.plain).accessibilityIdentifier("taskDelivery")
                        }
                        if item.output == "partial" {
                            Label("有文件超出交付限制或无法安全读取，请在电脑上核对。", systemImage: "exclamationmark.triangle")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        if files.isEmpty {
                            if working || !checked {
                                ProgressView("正在核对成品…").controlSize(.small)
                            } else {
                                Button("重新查找任务成品", systemImage: "arrow.clockwise") {
                                    Task { await load(force: true) }
                                }.font(.subheadline)
                            }
                        }
                    }
                }.padding(.vertical, 6)
                    .task(id: item.id) { if files.isEmpty { await load(force: false) } }
                    .sheet(item: $opened) { file in
                        NavigationStack {
                            DeliveryDetail(file: file, device: device)
                                .toolbar { ToolbarItem(placement: .cancellationAction) {
                                    Button("关闭") { opened = nil }
                                } }
                        }
                    }
            }
        }
    }

    @MainActor private func load(force: Bool) async {
        guard allowed, !working else { return }
        working = true
        defer { checked = true; working = false }
        let joining = fleet.fileReads[device.client] != nil
        // A job can finish just after the background refresh took its snapshot.
        let loaded = await fleet.synchronizeFiles(device, force: force || !checked)
        if joining, loaded, !Task.isCancelled, allowed, files.isEmpty {
            await fleet.synchronizeFiles(device, force: true)
        }
    }
}
