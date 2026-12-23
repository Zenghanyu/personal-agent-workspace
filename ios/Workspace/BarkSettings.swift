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
            if let device {
                let bark = fleet.online[device.id]?.bark
                Section("提醒来源") {
                    Picker("设备", selection: Binding(get: { device.client }, set: { choice = $0 })) {
                        ForEach(devices) { item in
                            Label(item.name, systemImage: item.icon).tag(item.client)
                        }
                    }.accessibilityIdentifier("barkDevice").disabled(working)
                    if let bark {
                        if bark.active {
                            Label(bark.paused ? "稍后重试" : "已开启", systemImage: "checkmark.seal.fill")
                                .foregroundStyle(bark.paused ? Color.orange : .green)
                            if let date = bark.expires {
                                LabeledContent("有效期至", value: Date(timeIntervalSince1970: date)
                                    .formatted(date: .abbreviated, time: .omitted))
                            }
                        } else {
                            Text("未绑定").foregroundStyle(.secondary)
                        }
                    } else if fleet.online[device.id] == nil {
                        Text("设备离线").foregroundStyle(.secondary)
                    } else {
                        Text("设备未开启后台提醒")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }

                if let info = fleet.barkMessage {
                    Section { Text(info).font(.callout).accessibilityIdentifier("barkMessage") }
                }
                if let bark {
                    if let ticket = fleet.barkTicket(for: device) {
                        Section {
                            Label("验证绑定", systemImage: "bell.and.waves.left.and.right")
                                .font(.headline)
                            Text("轻点通知或输入验证码")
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
                                SecureField("Bark 地址或密钥", text: $address)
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
                                     ? "请使用真实密钥"
                                     : "地址或密钥无效")
                                    .font(.footnote).foregroundStyle(.orange)
                            } else if key != nil {
                                Label("已识别密钥", systemImage: "checkmark.circle")
                                    .font(.footnote).foregroundStyle(.green)
                            }
                            Button { send(device) } label: {
                                if busy || fleet.barkRegistration != nil { ProgressView() }
                                else { Label("发送绑定测试", systemImage: "paperplane") }
                            }.disabled(key == nil || working).accessibilityIdentifier("barkTest")
                        } header: { Text("绑定到 " + device.name) } footer: {
                            Text("设备加密保存密钥。Bark 仅接收提醒类型和编号。")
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
                            }
                        }
                        if let mode = bark.plans, fleet.coordinator?.client == device.client {
                            Section {
                                Picker("协作计划", selection: Binding(get: { mode }, set: { choice in
                                    if choice != mode { changePlans(choice, for: device) }
                                })) {
                                    ForEach(BarkPlans.allCases, id: \.self) { Text($0.label).tag($0) }
                                }.accessibilityIdentifier("barkPlans").disabled(working)
                            }
                        }
                        Section {
                            if !updating { Button("更新绑定") { updating = true } }
                            Button("停用后台提醒", role: .destructive) { disabling = true }
                        }.disabled(working)
                    }
                }
            } else {
                Text("暂无可用设备").foregroundStyle(.secondary)
            }
        }
        .navigationTitle("后台提醒").navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .onChange(of: choice) { resetFields(); fleet.barkMessage = nil }
        .onChange(of: phase) { if phase == .background { address = ""; code = "" } }
        .onChange(of: fleet.barkMessage) { if fleet.barkMessage?.contains("已开启") == true { updating = false } }
        .onDisappear { resetFields() }
        .refreshable { if let device { await fleet.refresh(device) } }
        .confirmationDialog("停用并删除这台手机的提醒绑定？", isPresented: $disabling, titleVisibility: .visible) {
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
                fleet.barkMessage = "\(device.name) 已停用后台提醒"
            } catch { fleet.barkMessage = Fleet.describeBarkFailure(error) }
        }
    }
}
