import SwiftUI

struct ExecutionRulesPage: View {
    @EnvironmentObject private var fleet: Fleet
    @AppStorage("automaticChat") private var automaticChat = true
    @AppStorage("automaticResume") private var automaticResume = false
    @State private var reset: Device?

    private var devices: [Device] {
        fleet.devices.filter { !Set($0.grants).isDisjoint(with: ["resume", "chat"]) }
    }

    var body: some View {
        Form {
            Section {
                Text("只在自定义模式下生效。发送时先看项目规则，再看设备规则，最后使用个人设置里的默认值。")
                Text("不改变配对权限，也不会替你回答问题或批准电脑上 Agent 发来的请求。")
            }.font(.footnote).foregroundStyle(.secondary)
            if devices.isEmpty {
                Text("没有已授权对话或接续的设备。").foregroundStyle(.secondary)
            }
            ForEach(devices) { device in
                Section {
                    if device.grants.contains("chat") {
                        picker(device, name: "助手对话", action: "chat", fallback: automaticChat)
                    }
                    if device.grants.contains("resume") {
                        picker(device, name: "接续会话", action: "resume", fallback: automaticResume)
                        if let status = fleet.online[device.id] {
                            ForEach(status.projects, id: \.self) { name in
                                let base = fleet.executionRules.rule(client: device.client, action: "resume")
                                let fallback = base == .inherit ? automaticResume : base == .automatic
                                picker(device, name: name, action: "resume", project: name, fallback: fallback)
                            }
                        } else {
                            Text("设备连接后可单独设置各项目。").font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    if fleet.executionRules.hasRules(device.client) {
                        Button("清除这台设备的规则", role: .destructive) { reset = device }
                    }
                } header: { Label(device.name, systemImage: device.icon) }
            }
        }
        .navigationTitle("设备和项目规则").navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("清除后，该设备将使用全局的自动执行设置。", isPresented: Binding(
            get: { reset != nil }, set: { if !$0 { reset = nil } }), titleVisibility: .visible, presenting: reset
        ) { device in
            Button("清除规则", role: .destructive) {
                fleet.changeRules(for: device) { $0.forget(device.client) }
            }
            Button("取消", role: .cancel) {}
        }
    }

    private func picker(_ device: Device, name: String, action: String, project: String? = nil,
                        fallback: Bool) -> some View {
        let current = fleet.executionRules.rule(client: device.client, action: action, project: project)
        let inherited = fallback ? "自动执行" : "先确认"
        return Menu {
            ForEach(AutomaticRule.allCases, id: \.self) { option in
                let title = option == .inherit ? "跟随默认（\(inherited)）" : option.title
                Button {
                    fleet.changeRules(for: device) {
                        $0.set(option, client: device.client, action: action, project: project)
                    }
                } label: {
                    if current == option { Label(title, systemImage: "checkmark") }
                    else { Text(title) }
                }
            }
        } label: {
            HStack {
                Label(name, systemImage: project != nil ? "folder" : action == "chat" ? "bubble.left" : "arrow.uturn.right")
                    .foregroundStyle(.primary).lineLimit(2)
                Spacer()
                Text(current == .inherit ? "默认 · \(inherited)" : current.title)
                    .foregroundStyle(current == .inherit ? Color.secondary : .indigo).font(.subheadline)
                Image(systemName: "chevron.up.chevron.down").font(.caption)
            }
        }.accessibilityIdentifier("automaticRule." + (project ?? action))
    }
}
