import AVFoundation
import SwiftUI
import VisionKit

struct PairDevice: View {
    @EnvironmentObject private var fleet: Fleet
    @Environment(\.dismiss) private var dismiss
    @State private var scanning = false
    @State private var text = ""
    @State private var busy = false
    @State private var failure: String?

    var body: some View {
        let preview = try? Invitation.parse(text)
        let conflict = preview.flatMap { fleet.pairingIssue($0.address) }
        NavigationStack {
            Form {
                Section {
                    Label("在电脑上打开 Workspace", systemImage: "desktopcomputer")
                    Text("连接同一个 Tailscale 网络。在电脑上选择要给这台 iPhone 的权限，点「生成配对码」。")
                        .font(.footnote).foregroundStyle(.secondary)
                    DisclosureGroup("VPS 或命令行配对") {
                        Text("python -m device invite")
                            .font(.subheadline.monospaced()).textSelection(.enabled)
                        Text("不方便扫码时，加上 --json 获取完整配对信息。请核对邀请中的权限。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section {
                    Button {
                        Task { await requestCamera() }
                    } label: {
                        Label("扫描二维码", systemImage: "qrcode.viewfinder")
                    }
                    SecureField("或粘贴完整的配对信息", text: $text)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .onChange(of: text) { failure = nil }
                } footer: {
                    Text("每个配对码只能使用一次，5 分钟内有效。连接前请核对名称、指纹与权限。不要转发配对码。")
                }
                if let invite = preview {
                    Section("核对设备") {
                        LabeledContent("名称", value: invite.name)
                        LabeledContent("地址", value: invite.endpoint.replacingOccurrences(of: "https://", with: ""))
                        Text("指纹  \(invite.address.displayedFingerprint)")
                            .font(.footnote.monospaced()).foregroundStyle(.secondary)
                        if let conflict {
                            Label(conflict.localizedDescription, systemImage: "exclamationmark.shield")
                                .font(.callout).foregroundStyle(.orange)
                                .accessibilityIdentifier("existingPairing")
                            ForEach(fleet.devices.filter { $0.address.endpoint == invite.endpoint }) { saved in
                                LabeledContent(saved.name, value: saved.address.displayedFingerprint)
                                    .font(.footnote.monospaced())
                            }
                        }
                    }
                    Section("这台 iPhone 将获得的权限") {
                        if let grants = invite.grants {
                            Text((["查看设备状态"] + grants.compactMap { Device.capabilities[$0] }).joined(separator: "、"))
                            if grants.contains("terminal") || grants.contains("resume") {
                                Label("终端或会话接续可以使用该电脑的系统账号执行命令。仅为可信手机授权。", systemImage: "exclamationmark.shield")
                                    .font(.footnote).foregroundStyle(.orange)
                            }
                            if grants.contains("review") {
                                Label("此手机可以批准电脑端 Agent 发来的操作。每次批准都可能立即执行。", systemImage: "hand.raised")
                                    .font(.footnote).foregroundStyle(.orange)
                            }
                            if grants.contains("replies") {
                                Label("已授权项目里的最近答复可能包含代码和私人信息。", systemImage: "text.bubble")
                                    .font(.footnote).foregroundStyle(.orange)
                            }
                            if grants.contains("skydive") {
                                Label("此手机可在观看时指示 Skydive 操作 Mac，包括已登录的应用。仅授权给可信手机。", systemImage: "cursorarrow.click")
                                    .font(.footnote).foregroundStyle(.orange)
                            }
                        } else {
                            Label("旧版配对码未列出权限，可能包含完整终端操作。请先在电脑上核实。", systemImage: "exclamationmark.shield")
                                .font(.footnote).foregroundStyle(.orange)
                        }
                    }
                }
                if let failure { Text(failure).foregroundStyle(.red) }
                Button {
                    Task { await pair() }
                } label: {
                    if busy { ProgressView().frame(maxWidth: .infinity) }
                    else { Text("确认配对").fontWeight(.semibold).frame(maxWidth: .infinity) }
                }.disabled(text.isEmpty || conflict != nil)
            }
            .navigationTitle("添加设备").navigationBarTitleDisplayMode(.inline)
            .disabled(busy)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }.disabled(busy)
                }
            }
            .interactiveDismissDisabled(busy)
            .fullScreenCover(isPresented: $scanning) {
                NavigationStack {
                    Scanner { result in
                        scanning = false
                        if let result { text = result }
                        else { failure = "无法打开相机，请粘贴配对信息。" }
                    }
                    .navigationTitle("扫描设备配对码").navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("关闭") { scanning = false } }
                }
            }
        }
    }

    @MainActor private func requestCamera() async {
        guard DataScannerViewController.isSupported,
              await AVCaptureDevice.requestAccess(for: .video), DataScannerViewController.isAvailable
        else {
            failure = "相机暂不可用，请检查相机权限，或直接粘贴配对信息。"
            return
        }
        scanning = true
    }

    @MainActor private func pair() async {
        busy = true
        defer { busy = false }
        do {
            try await fleet.pair(Invitation.parse(text))
            text = ""
            dismiss()
        } catch { failure = error.localizedDescription }
    }
}

private struct Scanner: UIViewControllerRepresentable {
    let receive: (String?) -> Void

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let receive: (String?) -> Void
        var delivered = false
        init(_ receive: @escaping (String?) -> Void) { self.receive = receive }

        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem],
                         allItems: [RecognizedItem]) {
            for item in addedItems where !delivered {
                if case .barcode(let barcode) = item, let text = barcode.payloadStringValue {
                    delivered = true
                    dataScanner.stopScanning()
                    receive(text)
                }
            }
        }

        func dataScanner(_ dataScanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
            if !delivered {
                delivered = true
                receive(nil)
            }
        }
    }

    func makeCoordinator() -> Coordinator { .init(receive) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let controller = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])],
                                                   recognizesMultipleItems: false, isHighlightingEnabled: true)
        controller.delegate = context.coordinator
        do { try controller.startScanning() }
        catch { DispatchQueue.main.async { receive(nil) } }
        return controller
    }

    func updateUIViewController(_ controller: DataScannerViewController, context: Context) {}
    static func dismantleUIViewController(_ controller: DataScannerViewController, coordinator: Coordinator) {
        controller.stopScanning()
    }
}
