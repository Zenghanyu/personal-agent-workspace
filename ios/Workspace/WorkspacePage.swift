import SwiftUI

struct QuietState: View {
    let title: String
    let symbol: String

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: symbol).font(.title.weight(.medium))
                .foregroundStyle(.tint).frame(width: 68, height: 68)
                .background(.tint.opacity(0.08), in: .circle).accessibilityHidden(true)
            Text(title).font(.headline).foregroundStyle(.secondary)
        }.padding(.horizontal, 20).multilineTextAlignment(.center)
    }
}

struct ConnectionLabel: View {
    let device: Device
    @EnvironmentObject private var fleet: Fleet
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let online = fleet.online[device.id] != nil
        let tint = online ? (scheme == .dark ? Color.mint : Color(red: 0.02, green: 0.40, blue: 0.31)) : .secondary
        Text(online ? "在线" : fleet.errors[device.id] == nil ? "连接中" : "离线")
            .font(.caption.weight(.medium)).foregroundStyle(tint)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 9).padding(.vertical, 5)
            .background(tint.opacity(0.09), in: .capsule)
    }
}

struct WorkspacePage: View {
    @EnvironmentObject private var fleet: Fleet
    @State private var selectedID: String?
    @State private var project: SearchProject?
    var selected: Device? {
        fleet.devices.first { $0.id == selectedID } ??
            fleet.devices.first { $0.role == "primary" } ?? fleet.host ?? fleet.devices.first
    }

    var body: some View {
        NavigationStack {
            Group {
                if let device = selected {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 20) {
                            Menu {
                                ForEach(fleet.devices) { item in
                                    Button { selectedID = item.id } label: {
                                        Label(item.name, systemImage: selected?.id == item.id ? "checkmark" : item.icon)
                                    }
                                }
                            } label: {
                                HStack(spacing: 12) {
                                    DeviceMark(device: device)
                                    VStack(alignment: .leading, spacing: 5) {
                                        Text(device.name).font(.headline).lineLimit(2).foregroundStyle(.primary)
                                        Text(device.label).font(.subheadline).foregroundStyle(.secondary)
                                    }
                                    Spacer(minLength: 2)
                                    ConnectionLabel(device: device)
                                    Image(systemName: "chevron.up.chevron.down").font(.caption.bold())
                                        .foregroundStyle(.secondary)
                                }
                                .padding(16).background(Color(.secondarySystemGroupedBackground),
                                                        in: .rect(cornerRadius: 22))
                            }.buttonStyle(.plain)
                            DeviceReconnect(device: device).id(device.client)
                            DeviceTools(device: device, project: $project)
                        }
                        .frame(maxWidth: 720).padding(.horizontal, 20).padding(.vertical, 16)
                        .frame(maxWidth: .infinity)
                    }
                    .background(Color(.systemGroupedBackground))
                    .refreshable { await fleet.refresh() }
                } else {
                    ContentUnavailableView {
                        Label("开始远程工作", systemImage: "desktopcomputer.and.macbook")
                    } actions: {
                        Button("添加设备") { fleet.pairing = true }.buttonStyle(.borderedProminent)
                    }
                }
            }
            .navigationTitle("工作台").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("添加设备", systemImage: "plus") { fleet.pairing = true } }
            .sheet(item: $project) { SearchSheet(project: $0) }
            .sheet(item: $fleet.openedDelivery) { route in
                DeliveryFromNotice(route: route)
                    .onAppear { selectedID = fleet.devices.first { $0.client == route.client }?.id }
            }
        }
    }
}

struct DeviceTools: View {
    let device: Device
    @Binding var project: SearchProject?
    @EnvironmentObject private var fleet: Fleet
    @Environment(\.dynamicTypeSize) private var typeSize
    var status: DeviceStatus? { fleet.online[device.id] }
    var grants: [String] { status?.grants ?? device.grants }

    var body: some View {
        let columns = [GridItem(.adaptive(minimum: typeSize.isAccessibilitySize ? 250 : 132), spacing: 12)]
        LazyVGrid(columns: columns, spacing: 12) {
            if grants.contains("terminal") {
                NavigationLink { ShellList(device: device) } label: {
                    tile("终端", "terminal.fill", .indigo)
                }.accessibilityIdentifier("workspaceTerminal")
            }
            if grants.contains("screen") {
                NavigationLink { ScreenPage(device: device) } label: {
                    tile("实时屏幕", "display", .blue)
                }
            }
            if fleet.canReadFiles(device) {
                NavigationLink { DeliveryPage(device: device) } label: {
                    tile("成果文件", "tray.full.fill", .teal,
                         count: fleet.deliveries[device.client]?.files.count)
                }
            }
            if grants.contains("sessions") {
                NavigationLink {
                    SessionList(scope: ProjectSessions(device: device, project: nil)) { fleet.open($0) }
                        .navigationTitle("智能体会话").navigationBarTitleDisplayMode(.inline)
                } label: {
                    tile("智能体会话", "bubble.left.and.bubble.right.fill", .purple,
                         count: status == nil ? nil : fleet.catalogs[device.id]?.sessions.count)
                }.accessibilityIdentifier("workspaceSessions")
            }
            if grants.contains("preview") {
                NavigationLink { ProjectSites(device: device) } label: {
                    tile("网页预览", "safari.fill", .blue)
                }
            }
            if grants.contains("monitor") {
                NavigationLink { MonitorPage(device: device) } label: {
                    tile("运行状态", "waveform.path.ecg", .teal)
                }
            }
        }.buttonStyle(.plain)
        if let projects = status?.projects, !projects.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Text("项目").font(.headline).accessibilityAddTraits(.isHeader)
                VStack(spacing: 0) {
                    ForEach(projects, id: \.self) { name in
                        if name != projects.first { Divider().padding(.leading, 34) }
                        Button {
                            project = SearchProject(client: device.client, name: name)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "folder.fill").foregroundStyle(.tint)
                                    .frame(width: 22).accessibilityHidden(true)
                                Text(name).lineLimit(2)
                                Spacer()
                                Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
                            }.frame(minHeight: 56).contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityIdentifier("projectOverview." + name)
                    }
                }.padding(.horizontal, 16)
                    .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 20))
            }
        }
    }

    private func tile(_ title: String, _ symbol: String, _ tint: Color, count: Int? = nil) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Image(systemName: symbol).font(.title3.weight(.medium))
                    .foregroundStyle(tint).frame(width: 36, height: 36)
                    .background(tint.opacity(0.10), in: .rect(cornerRadius: 11))
                    .accessibilityHidden(true)
                Spacer(minLength: 0)
                if let count {
                    Text("\(count)").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            Text(title).font(.body.weight(.semibold)).foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 20))
        .contentShape(.rect).accessibilityElement(children: .ignore)
        .accessibilityLabel(title).accessibilityValue(count.map(String.init) ?? "")
    }
}
