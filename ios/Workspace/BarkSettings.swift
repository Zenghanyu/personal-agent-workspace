import SwiftUI

struct BarkSettings: View {
    @EnvironmentObject private var fleet: Fleet
    @Environment(\.scenePhase) private var phase
    @State private var choice: String?
    @State private var address = ""
    @State private var code = ""
    @State private var busy = false
    @State private var disabling = false
    @State private var updating = false
    @FocusState private var writing: Bool

    private var devices: [Device] {
        fleet.devices.filter { !Set($0.grants).isDisjoint(with: ["chat", "review", "resume"]) }
            .sorted { $0.role == "primary" && $1.role != "primary" }
    }
    private var device: Device? { devices.first { $0.client == choice } ?? devices.first }
    private var working: Bool { busy || fleet.barkVerifying || fleet.barkRegistration != nil }
    private var key: String? { BarkKey.parse(address) }

    var body: some View {
        Form {
            Section {
                Label("离开 Workspace 后也能收到请求", systemImage: "bell.badge.fill")
                    .font(.headline).foregroundStyle(.indigo)
                Text("Bark 首页点 Enable 并允许通知，再点 GET 示例下方的 Copy。回到这里粘贴即可。")
                    .font(.callout)
                Link("在 App Store 打开 Bark", destination: URL(string: "https://apps.apple.com/app/id1403753865")!)
            }
            if let device {
                let bark = fleet.online[device.id]?.bark
                Section("发送提醒的设备") {
                    Picker("设备", selection: Binding(get: { device.client }, set: { choice = $0 })) {
                        ForEach(devices) { item in
                            Label(item.name, systemImage: item.icon).tag(item.client)
                        }
                    }.accessibilityIdentifier("barkDevice").disabled(working)
                    if let bark {
                        if bark.active {
                            Label(bark.paused ? "发送遇到问题，稍后将重试" : "已验证并开启", systemImage: "checkmark.seal.fill")
                                .foregroundStyle(bark.paused ? Color.orange : .green)
                            if let date = bark.expires {
                                LabeledContent("有效期至", value: Date(timeIntervalSince1970: date)
                                    .formatted(date: .abbreviated, time: .omitted))
                            }
                        } else {
                            Text("未绑定").foregroundStyle(.secondary)
                        }
                    } else if fleet.online[device.id] == nil {
                        Text("设备离线，连接后才能绑定或停用。").foregroundStyle(.secondary)
                    } else {
                        Text("请在设备端运行 python -m device bark enable，并重启 Workspace 节点。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }

                if let info = fleet.barkMessage {
                    Section { Text(info).font(.callout).accessibilityIdentifier("barkMessage") }
                }
                if let bark {
                    if let ticket = fleet.barkTicket(for: device) {
                        Section {
                            Label("请点 Bark 的绑定通知", systemImage: "bell.and.waves.left.and.right")
                                .font(.headline)
                            Text("也可在这里手动输入 6 位验证码。验证成功后才会开启提醒。")
                                .font(.callout).foregroundStyle(.secondary)
                            TextField("6 位验证码", text: $code)
                                .keyboardType(.numberPad).textContentType(.oneTimeCode)
                                .focused($writing).accessibilityIdentifier("barkCode")
                                .onChange(of: code) { code = String(code.filter { $0.isASCII && $0.isNumber }.prefix(6)) }
                            Button("验证并开启") {
                                writing = false
                                Task { await fleet.confirmBark(ticket: ticket.ticket, code: code, device: device); code = "" }
                            }.disabled(code.count != 6 || working)
                            Button("重新输入地址") {
                                fleet.setBarkTicket(nil, for: device)
                                fleet.barkMessage = nil
                                updating = true
                                code = ""
                            }.disabled(working)
                        }
                    } else if !bark.active || updating {
                        Section {
                            HStack {
                                SecureField("推送地址、GET 示例或 Key", text: $address)
                                    .textInputAutocapitalization(.never).autocorrectionDisabled().focused($writing)
                                    .accessibilityIdentifier("barkKey")
                                if address.isEmpty {
                                    PasteButton(payloadType: String.self) { strings in
                                        writing = false
                                        address = strings.first ?? ""
                                    }.labelStyle(.titleOnly).buttonStyle(.borderless)
                                        .accessibilityIdentifier("barkPaste")
                                } else {
                                    Button("清空", systemImage: "xmark.circle.fill") { address = "" }
                                        .labelStyle(.iconOnly).buttonStyle(.borderless).foregroundStyle(.secondary)
                                        .accessibilityIdentifier("barkClear")
                                }
                            }
                            if !address.isEmpty && key == nil {
                                Text(BarkKey.placeholder(address)
                                     ? "YOUR_KEY 是示例。请在 Bark 点 Enable 并允许通知，再点 Copy 重新复制。"
                                     : "请粘贴 Bark 的 GET 示例、默认服务器地址或完整设备 Key。")
                                    .font(.footnote).foregroundStyle(.orange)
                            } else if key != nil {
                                Label("已识别 Bark 设备 Key", systemImage: "checkmark.circle")
                                    .font(.footnote).foregroundStyle(.green)
                            }
                            Button { send(device) } label: {
                                if busy || fleet.barkRegistration != nil { ProgressView() }
                                else { Label("发送绑定测试", systemImage: "paperplane") }
                            }.disabled(key == nil || working).accessibilityIdentifier("barkTest")
                        } header: { Text("绑定到 " + device.name) } footer: {
                            Text("发送后，选中的设备会联系 Bark 官方服务器。验证码 5 分钟内有效。手机不保存推送密钥，绑定后由所选设备加密保存。")
                        }
                    }
                    if bark.active {
                        if let mode = bark.results {
                            Section {
                                Picker("任务结果", selection: Binding(get: { mode }, set: { choice in
                                    if choice != mode { changeResults(choice, for: device) }
                                })) {
                                    ForEach(BarkResults.allCases, id: \.self) { Text($0.label).tag($0) }
                                }.accessibilityIdentifier("barkResults").disabled(working)
                            } footer: {
                                Text("只影响这台设备的后台任务通知。授权、提问和待确认任务仍会提醒。任务结果只发送通用提示，不含回复或文件名。")
                            }
                        }
                        if let mode = bark.plans, fleet.coordinator?.client == device.client {
                            Section {
                                Picker("协作计划", selection: Binding(get: { mode }, set: { choice in
                                    if choice != mode { changePlans(choice, for: device) }
                                })) {
                                    ForEach(BarkPlans.allCases, id: \.self) { Text($0.label).tag($0) }
                                }.accessibilityIdentifier("barkPlans").disabled(working)
                            } footer: {
                                Text("按整个计划提醒。步骤失败导致无法继续，或等候期间到期时也能收到。通知不含计划名和步骤内容。")
                            }
                        }
                        Section {
                            if !updating { Button("更新绑定") { updating = true } }
                            Button("停用这台设备的 Bark", role: .destructive) { disabling = true }
                        }.disabled(working)
                    }
                }
                Section {
                    Text("Bark 只收到提醒类型和打开请求所需的编号。设备名、项目名、命令、问题和回答都留在 Workspace 内。点提醒可以查看请求，授权仍需你在助手里操作。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } else {
                Text("请先配对支持助手对话、授权或会话接续的设备。").foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Bark 后台提醒").navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .onChange(of: choice) { resetFields(); fleet.barkMessage = nil }
        .onChange(of: phase) { if phase == .background { address = ""; code = "" } }
        .onChange(of: fleet.barkMessage) { if fleet.barkMessage?.contains("已开启") == true { updating = false } }
        .onDisappear { resetFields() }
        .refreshable { if let device { await fleet.refresh(device) } }
        .confirmationDialog("停用后，设备会删除这台手机的 Bark 绑定。", isPresented: $disabling, titleVisibility: .visible) {
            Button("停用提醒", role: .destructive) { if let device { disable(device) } }
            Button("取消", role: .cancel) {}
        }
    }

    private func resetFields() {
        address = ""
        code = ""
        updating = false
        writing = false
    }

    private func send(_ device: Device) {
        guard !working, let key else { return }
        writing = false
        address = ""
        fleet.beginBark(key: key, on: device)
    }

    private func changeResults(_ mode: BarkResults, for device: Device) {
        guard !working else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                try await Node(device).barkResults(mode)
                try await fleet.verifyConnection(to: device)
                guard fleet.online[device.id]?.bark?.results == mode else { throw NodeError.reply }
                fleet.barkMessage = device.name + " · 任务结果通知 · " + mode.label
            } catch { fleet.barkMessage = Fleet.describeBarkFailure(error) }
        }
    }

    private func changePlans(_ mode: BarkPlans, for device: Device) {
        guard !working, fleet.coordinator?.client == device.client else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                try await Node(device).barkPlans(mode)
                try await fleet.verifyConnection(to: device)
                guard fleet.online[device.id]?.bark?.plans == mode else { throw NodeError.reply }
                fleet.barkMessage = device.name + " · 协作计划通知 · " + mode.label
            } catch { fleet.barkMessage = Fleet.describeBarkFailure(error) }
        }
    }

    private func disable(_ device: Device) {
        guard !working else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                try await Node(device).delete("notifications/bark")
                fleet.setBarkTicket(nil, for: device)
                try await fleet.verifyConnection(to: device)
                resetFields()
                fleet.barkMessage = "\(device.name) 已停用 Bark"
            } catch { fleet.barkMessage = Fleet.describeBarkFailure(error) }
        }
    }
}
