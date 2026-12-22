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
            Section {
                NavigationLink {
                    BarkSettings()
                } label: {
                    let count = fleet.online.values.filter { $0.bark?.active == true }.count
                    HStack {
                        Label("Bark 后台提醒", systemImage: "bell.and.waves.left.and.right")
                        Spacer()
                        Text(count == 0 ? "去绑定" : "\(count) 台已开启").foregroundStyle(.secondary)
                    }
                }.accessibilityIdentifier("barkSettings")
            } footer: {
                Text("可在 Workspace 挂起时收到授权和提问，也可订阅任务结果和协作计划提醒。需另行安装 Bark，允许它发送通知。")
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
            } header: {
                Text("Workspace 系统通知")
            } footer: {
                Text("点通知回到助手，核对原始请求后再回答或授权。关闭系统通知仍可在助手页处理。")
            }

            Section {
                Toggle("显示设备、项目与 Agent", isOn: $source)
                Toggle("任务完成或失败", isOn: $results)
                Toggle("发现新成果文件", isOn: $files)
                    .accessibilityIdentifier("notifyFiles")
                    .onChange(of: files) { if !files { fleet.arrivals.removeAll() } }
                Toggle("设备连续离线", isOn: $offline)
                Toggle("离开 App 后再提醒一次", isOn: $remind)
            } header: { Text("本地提醒") } footer: {
                Text("App 在前台时发现新请求和文件。离开后可对已收到、仍有时间处理的请求再提醒一次。通知不包含文件名、命令、问题正文或答案。")
            }.disabled(!notifications.active)

            Section {
                if let environment = WorkspaceNotifications.environment {
                    if fleet.devices.isEmpty { Text("先配对一台设备").foregroundStyle(.secondary) }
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
                } else {
                    Label("未配置 Apple 直推", systemImage: "bell.badge.slash")
                    Text("本版本可使用上方的 Bark 后台提醒，无需更换开发者账号。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } header: { Text("Apple 远程推送") } footer: {
                if WorkspaceNotifications.environment != nil {
                    Text("仅向勾选的设备登记 Apple 推送令牌。远程提醒只含请求类型与随机编号。离线时更改开关，需重连后才能同步。")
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
