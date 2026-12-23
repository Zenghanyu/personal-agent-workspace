import SwiftUI
import UserNotifications

struct NotificationSettings: View {
    @EnvironmentObject private var fleet: Fleet
    @EnvironmentObject private var notifications: WorkspaceNotifications
    @Environment(\.openURL) private var openURL
    @AppStorage("workspace.notifySource") private var source = false
    @AppStorage("workspace.notifyResults") private var results = true
    @AppStorage("workspace.notifyOffline") private var offline = true
    @AppStorage("workspace.notifyFiles") private var files = false
    @AppStorage("workspace.notifyReminder") private var remind = false
    @State private var busy = false

    var body: some View {
        Form {
            if fleet.devices.contains(where: { device in
                !Set(device.grants).isDisjoint(with: ["chat", "review", "resume"]) &&
                (fleet.online[device.id]?.bark != nil || fleet.barkTicket(for: device) != nil)
            }) {
                NavigationLink {
                    BarkSettings()
                } label: {
                    let count = fleet.online.values.filter { $0.bark?.active == true }.count
                    HStack {
                        Label("后台提醒", systemImage: "bell.and.waves.left.and.right")
                        Spacer()
                        Text(count == 0 ? "未绑定" : "\(count) 台已开启").foregroundStyle(.secondary)
                    }
                }.accessibilityIdentifier("barkSettings")
            }
            Section {
                if notifications.permission == .denied {
                    Button("在 iPhone 设置中允许通知") {
                        if let url = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(url) }
                    }
                } else {
                    Toggle("授权与提问提醒", isOn: Binding(
                        get: { notifications.active },
                        set: { value in
                            busy = true
                            Task {
                                await notifications.setEnabled(value)
                                busy = false
                            }
                        }
                    )).disabled(!notifications.ready || busy).accessibilityIdentifier("enableNotices")
                }
                if let failure = notifications.failure { Text(failure).font(.footnote).foregroundStyle(.orange) }
            } header: { Text("系统通知") }

            if notifications.active {
                Section {
                    Toggle("显示设备、项目与 Agent", isOn: $source)
                    Toggle("任务完成或失败", isOn: $results)
                    Toggle("发现新成果文件", isOn: $files)
                        .accessibilityIdentifier("notifyFiles")
                        .onChange(of: files) { if !files { fleet.arrivals.removeAll() } }
                    Toggle("设备连续离线", isOn: $offline)
                    Toggle("离开后再提醒", isOn: $remind)
                } header: { Text("本地提醒") }
            }

            if let environment = WorkspaceNotifications.environment, !fleet.pushNodes.isEmpty {
                Section {
                    ForEach(fleet.pushNodes, id: \.device.client) { node in
                        let client = node.device.client
                        let selected = notifications.subscriptions.contains(client)
                        VStack(alignment: .leading, spacing: 4) {
                            Toggle(node.device.name, isOn: Binding(
                                get: { notifications.subscriptions.contains(client) },
                                set: { enabled in
                                    if enabled { notifications.subscriptions.insert(client) }
                                    else { notifications.subscriptions.remove(client) }
                                }
                            )).disabled(!selected && (!notifications.active || node.environment != environment))
                            Text(status(node, environment: environment))
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    if let problem = notifications.registrationProblem {
                        Text(problem).font(.footnote).foregroundStyle(.orange)
                    }
                } header: { Text("Apple 远程推送") } footer: {
                    Text("仅向选中的设备登记推送令牌。")
                }
            }
        }
        .navigationTitle("通知").navigationBarTitleDisplayMode(.inline)
        .task { await notifications.refresh() }
    }

    private func status(_ node: PushNode, environment: String) -> String {
        let client = node.device.client
        if fleet.online[node.device.id] == nil { return "设备离线，等待重新连接" }
        if notifications.failed.contains(client) { return "同步失败，等待重新连接" }
        guard node.environment == environment else { return "设备未配置匹配的推送服务" }
        if !notifications.active || !notifications.subscriptions.contains(client) {
            return node.subscribed ? "正在停止" : "未开启"
        }
        return notifications.registered.contains(client) ? "已登记" : "等待登记"
    }
}
