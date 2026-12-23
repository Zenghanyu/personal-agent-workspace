import CryptoKit
import SwiftUI

enum LinkPurpose: String, Codable, Sendable, CaseIterable {
    case cache, coordinator
    var title: String { self == .cache ? "文件暂存" : "协作调度" }
    var detail: String {
        self == .cache ? "文件和保留时间仍由你每次选择。"
            : "主机可查看计划标题、项目名、工具和进度，放行或取消已登记的步骤。"
    }

    func supports(_ target: Device, _ status: DeviceStatus) -> Bool {
        guard status.id == target.id, status.role == target.role else { return false }
        let granted = Set(status.grants).intersection(target.grants)
        switch self {
        case .cache:
            return ["host", "secondary"].contains(target.role) && status.cacheReceiver == true &&
                granted.isSuperset(of: ["files", "upload"])
        case .coordinator:
            return target.role == "host" && status.planHost == true && granted.contains("chat")
        }
    }

    func connected(_ target: Device, on source: DeviceStatus) -> Bool {
        let ids = self == .cache ? source.cacheTargets : source.planTargets
        return ids?.contains(target.cacheMarker) == true
    }
}

/// Intentionally has no phone identifier, pairing ticket, token, name or project data.
struct LinkIdentity: Encodable, Sendable {
    let id, address: String
    let port: Int
    let certificate: String

    init(_ device: Device, certificate der: Data) throws {
        let url = try device.address.checkedURL()
        let digest = SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
        guard !der.isEmpty, digest == device.address.pin, let host = url.host, let port = url.port
        else { throw NodeError.identity }
        let body = der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        self.certificate = "-----BEGIN CERTIFICATE-----\n" +
            body.trimmingCharacters(in: .newlines) + "\n-----END CERTIFICATE-----\n"
        guard certificate.utf8.count <= 4096 else { throw NodeError.reply }
        id = device.id
        address = host
        self.port = port
    }
}

struct LinkWindow: Decodable, Sendable {
    let nonce: String
    let purpose: LinkPurpose
    let seconds: Int
    let submitted: Bool
    var marker: String? = nil
    var endpoint: String? = nil

    func checked() throws -> Self {
        guard BarkLink.isHex(nonce, length: 32), (1...120).contains(seconds),
              submitted ? (BarkLink.isHex(marker ?? "", length: 64) && endpoint != nil) :
                (marker == nil && endpoint == nil) else { throw NodeError.reply }
        return self
    }

    func matches(_ target: Device) -> Bool {
        submitted && target.cacheMarker == marker && target.address.endpoint == endpoint
    }
}

extension Node {
    func linkWindow() async throws -> LinkWindow? {
        do {
            let window: LinkWindow = try await get("peer-setup")
            return try window.checked()
        } catch NodeError.response(404, _) { return nil }
    }

    func propose(_ target: Device, in window: LinkWindow) async throws {
        struct Proposal: Encodable { let nonce: String; let purpose: LinkPurpose; let peer: LinkIdentity }
        struct Receipt: Decodable { let pending: Bool }
        guard !window.submitted else { throw NodeError.reply }
        let identity = try await Node(target).publicPeer(target, purpose: window.purpose)
        try Task.checkCancellation()
        let receipt: Receipt = try await post("peer-setup", Proposal(
            nonce: window.nonce, purpose: window.purpose, peer: identity))
        guard receipt.pending else { throw NodeError.reply }
    }
}

struct PeerSetupPage: View {
    let source: Device
    @EnvironmentObject private var fleet: Fleet
    @Environment(\.scenePhase) private var phase
    @State private var window: LinkWindow?
    @State private var pending: (target: Device, window: LinkWindow)?
    @State private var success: String?
    @State private var issue: String?
    @State private var sending = false
    @State private var checked = false
    @State private var checking = false

    private func candidates(_ purpose: LinkPurpose) -> [Device] {
        guard let origin = fleet.online[source.id] else { return [] }
        return fleet.devices.filter { other in
            guard other.id != source.id, let status = fleet.online[other.id] else { return false }
            return purpose.supports(other, status) && !purpose.connected(other, on: origin)
        }
    }

    var body: some View {
        List {
            Section {
                LabeledContent("电脑", value: source.name)
                LabeledContent("手机配对尾号", value: source.pairedPhoneSuffix)
            }
            if let success {
                Section {
                    Label(success, systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green).accessibilityLabel(success)
                        .accessibilityIdentifier("peerSetupComplete")
                }
            }
            if let pending {
                Section {
                    Label("请在电脑上确认\(pending.window.purpose.title)", systemImage: "desktopcomputer")
                        .font(.headline).accessibilityIdentifier("peerSetupPending")
                    Text(pending.target.name)
                    identity(pending.target)
                } footer: {
                    Text("只在地址和指纹与电脑显示的内容完全一致时添加。关联对电脑上具备相应权限的配对生效。")
                }
            } else if let window {
                if window.submitted {
                    Section { Text("待核对的服务器与当前配对不符。请在电脑上取消接收后重试。") }
                } else {
                    Section {
                        ForEach(candidates(window.purpose), id: \.client) { target in
                            VStack(alignment: .leading, spacing: 8) {
                                Label(target.name, systemImage: target.icon).font(.headline)
                                identity(target)
                                Button("发送到电脑核对", systemImage: "paperplane") {
                                    send(target, window)
                                }.buttonStyle(.bordered).disabled(sending)
                                    .accessibilityIdentifier("sendPeerIdentity")
                            }.padding(.vertical, 5)
                        }
                        if candidates(window.purpose).isEmpty {
                            Text(window.purpose == .cache
                                ? "暂无可添加的目标。请确认服务器在线，已配对此手机并允许文件读写。"
                                : "暂无可添加的主机。请确认智能体主机在线，已配对此手机并允许对话。")
                                .foregroundStyle(.secondary)
                        }
                    } header: {
                        Text("\(window.purpose.title) · 电脑还将等待 \(window.seconds) 秒")
                    } footer: {
                        Text("只发送服务器编号、私网地址、端口和公开证书。\(window.purpose.detail)")
                    }
                }
            } else if !checked {
                ProgressView("正在检查电脑…")
            } else {
                Section("在电脑上开始") {
                    Label("打开「已配对的手机」，选中上面的手机尾号。", systemImage: "1.circle")
                    Label("点「设备互联」，选文件暂存或协作调度，再点「开始接收」。", systemImage: "2.circle")
                    Label("在这里选择要关联的服务器，最后回到电脑确认。", systemImage: "3.circle")
                }
            }
            if let issue { Section { Text(issue).foregroundStyle(.secondary) } }
            if let status = fleet.online[source.id] {
                ForEach(LinkPurpose.allCases, id: \.self) { purpose in
                    let linked = fleet.devices.filter { $0.id != source.id && purpose.connected($0, on: status) }
                    if !linked.isEmpty {
                        Section("已关联 · " + purpose.title) {
                            ForEach(linked, id: \.client) { device in
                                Label(device.name, systemImage: device.icon)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("设备互联").navigationBarTitleDisplayMode(.inline)
        .task(id: phase) {
            guard phase == .active else { return }
            while !Task.isCancelled {
                await update()
                try? await Task.sleep(for: .seconds(2))
            }
        }
        .refreshable { await fleet.refresh(); await update() }
    }

    private func identity(_ device: Device) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(device.address.endpoint.replacingOccurrences(of: "https://", with: ""))
            Text("指纹  " + device.address.displayedFingerprint)
        }.font(.footnote.monospaced()).foregroundStyle(.secondary)
    }

    @MainActor private func update() async {
        guard !sending, !checking, fleet.devices.contains(where: { $0.client == source.client }) else { return }
        checking = true
        defer { checking = false }
        do {
            let node = try Node(source)
            let fresh = try await node.linkWindow()
            guard !Task.isCancelled, !sending else { return }
            checked = true
            if let sent = pending, fresh?.nonce != sent.window.nonce {
                let status = try await node.status()
                guard !Task.isCancelled, !sending else { return }
                if status.id == source.id, sent.window.purpose.connected(sent.target, on: status) {
                    success = "已关联 \(sent.target.name) · \(sent.window.purpose.title)"
                    issue = nil
                } else {
                    issue = "接收已结束，尚未确认关联。请在电脑上核对。"
                }
                pending = nil
                await fleet.refresh(source, waitForFiles: false)
            }
            if let fresh, fresh.nonce != window?.nonce { issue = nil; success = nil }
            if let fresh, fresh.submitted {
                // Only ever display an existing local pairing. Never connect to a returned address.
                if let target = fleet.devices.first(where: { $0.id != source.id && fresh.matches($0) }) {
                    pending = (target, fresh)
                    issue = nil
                } else {
                    pending = nil
                }
            }
            window = fresh
        } catch {
            guard !Task.isCancelled else { return }
            checked = true
            window = nil
            issue = "暂时无法连接电脑，正在重新检查。"
        }
    }

    @MainActor private func send(_ target: Device, _ request: LinkWindow) {
        guard !sending, pending == nil, window?.nonce == request.nonce,
              candidates(request.purpose).contains(where: { $0.client == target.client }) else { return }
        sending = true
        issue = nil
        Task {
            defer { sending = false }
            do {
                try await Node(source).propose(target, in: request)
                pending = (target, request)
            } catch {
                issue = "未能确认电脑是否收到。请在电脑上查看，必要时重新开启接收。"
            }
        }
    }
}
