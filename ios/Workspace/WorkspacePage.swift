import SwiftUI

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
                    List {
                        Section {
                            Menu {
                                ForEach(fleet.devices) { device in
                                    Button { selectedID = device.id } label: {
                                        Label(device.name, systemImage: selected?.id == device.id ? "checkmark" : device.icon)
                                    }
                                }
                            } label: {
                                HStack(spacing: 12) {
                                    DeviceMark(device: device)
                                    VStack(alignment: .leading, spacing: 6) {
                                        Text(device.name).font(.headline).foregroundStyle(.primary)
                                        Text(device.label + (fleet.online[device.id] != nil ? " · 在线" :
                                            fleet.errors[device.id] == nil ? " · 正在连接" : " · 离线"))
                                            .foregroundStyle(.secondary).font(.subheadline)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.up.chevron.down")
                                }.padding(.vertical, 5)
                            }
                            DeviceReconnect(device: device).id(device.client)
                        }
                        DeviceTools(device: device, project: $project)
                    }.refreshable { await fleet.refresh() }
                } else {
                    ContentUnavailableView {
                        Label("开始远程工作", systemImage: "desktopcomputer.and.macbook")
                    } description: {
                        Text("连接工作电脑或 VPS 后，在这里打开终端和项目。")
                    } actions: {
                        Button("添加设备") { fleet.pairing = true }.buttonStyle(.borderedProminent)
                    }
                }
            }
            .navigationTitle("工作台")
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
    var status: DeviceStatus? { fleet.online[device.id] }
    var grants: [String] { status?.grants ?? device.grants }

    var body: some View {
        Section("远程工作") {
            if grants.contains("monitor") {
                NavigationLink { MonitorPage(device: device) } label: {
                    Label("运行状态", systemImage: "waveform.path.ecg")
                }
            }
            if grants.contains("preview") {
                NavigationLink { ProjectSites(device: device) } label: {
                    Label("网页预览", systemImage: "safari")
                }
            }
            if grants.contains("screen") {
                NavigationLink { ScreenPage(device: device) } label: {
                    Label("实时屏幕", systemImage: "display")
                }
            }
            if fleet.canReadFiles(device) {
                NavigationLink { DeliveryPage(device: device) } label: {
                    HStack {
                        Label("成果文件", systemImage: "tray.full")
                        Spacer()
                        if let count = fleet.deliveries[device.client]?.files.count {
                            Text("\(count)").foregroundStyle(.secondary).monospacedDigit()
                        }
                    }
                }
            }
            if grants.contains("terminal") {
                NavigationLink { ShellList(device: device) } label: {
                    Label("终端", systemImage: "terminal.fill")
                }.accessibilityIdentifier("workspaceTerminal")
            }
            if grants.contains("sessions") {
                Button {
                    fleet.selection = 3
                    fleet.displaySessions = true
                } label: { Label("智能体会话", systemImage: "bubble.left.and.bubble.right") }
            }
        }
        if let projects = status?.projects, !projects.isEmpty {
            Section("项目") {
                ForEach(projects, id: \.self) { name in
                    Button {
                        project = SearchProject(client: device.client, name: name)
                    } label: {
                        HStack {
                            Label(name, systemImage: "folder")
                            Spacer()
                            Image(systemName: "chevron.right").font(.footnote.bold()).foregroundStyle(.tertiary)
                        }.contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).accessibilityIdentifier("projectOverview." + name)
                }
            }
        }
    }
}
