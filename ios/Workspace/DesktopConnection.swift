import Foundation

enum DesktopReason: String, Codable, CaseIterable, Identifiable {
    case visualCheck, windowOnly, canvas
    var id: String { rawValue }
    var label: String {
        switch self {
        case .visualCheck: "检查界面上的实际效果"
        case .windowOnly: "只能在桌面窗口内操作"
        case .canvas: "需要画布或图形操作"
        }
    }
}

struct DesktopRequest: Encodable {
    let id = UUID().uuidString.lowercased()
    let prompt: String
    let reason: DesktopReason
    let seconds: Int
    let confirmed: Bool

    var valid: Bool {
        let clean = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return confirmed && (15...90).contains(seconds) && !clean.isEmpty &&
            clean.unicodeScalars.count <= 2000 && !prompt.contains("\0")
    }
}

struct DesktopEvent: Decodable {
    enum Phase: String, Decodable {
        case opening, sent, working, closing, ended
        var label: String {
            switch self {
            case .opening: "正在打开 Skydive"
            case .sent: "指令已发送，正在核对"
            case .working: "Skydive 正在操作"
            case .closing: "正在退出并核实进程"
            case .ended: "本次协助已结束"
            }
        }
    }
    let phase: Phase
    let issue: String?
    let closed, sent, forced: Bool?

    static let uncertain = Self(phase: .ended, issue: "exitUnconfirmed", closed: nil, sent: nil, forced: nil)

    var requiresCheck: Bool {
        closed == false || issue == "exitUnconfirmed" ||
            (phase == .ended && closed == nil && (sent != false || issue == nil))
    }
    var summary: String {
        if requiresCheck { return Self.message("exitUnconfirmed") }
        var text: String
        if let issue { text = Self.message(issue) }
        else if sent == true && closed == true { text = "已观察到动作结束，请核对屏幕上的结果。" }
        else { text = "无法确认实际执行结果。" }
        if closed == true { text += forced == true ? " 已强制退出本次进程。" : " 已核实退出。" }
        return text
    }
    static func message(_ value: String) -> String {
        switch value {
        case "ready": "可以尝试文字协助。桌面控件是否可用需要在执行时核实。"
        case "alreadyOpen": "Mac 上已有 Skydive，无法接管。请先在电脑上检查已有会话。"
        case "busy": "已有其他桌面任务正在进行。"
        case "accessibility": "请在 Mac 的系统设置中检查 WorkspaceSkydive 的辅助功能权限。"
        case "missing", "unsupported": "需要受支持的 Mac 系统及已安装的 ChatGPT 桌面版。"
        case "desktopLocked": "Mac 当前无法使用桌面，请在电脑上解锁。"
        case "hostClosed": "请先在 Mac 打开 ChatGPT 主窗口。"
        case "launcherMissing": "未找到可核实的 Skydive 入口，本次没有提交。"
        case "inputUnavailable": "没有唯一可用的空输入框，本次没有发送。"
        case "sendUnavailable", "launchUncertain", "unconfirmed": "无法确认动作是否完成。请先检查 Mac，避免重复操作。"
        case "listening": "检测到语音状态，已停止文字协助。"
        case "connectionLost": "连接中断，请核对屏幕上的操作结果。"
        case "screenRequired": "需先看到实时画面，本次未发出指令。"
        case "not_granted": "此配对已无法继续操作。"
        case "helperChanged": "本地辅助工具发生变化，请电脑所有者重新核对。"
        case "exitUnconfirmed": "未能核实退出。请立即在 Mac 检查 Skydive 和麦克风，必要时手动停止并退出。"
        case "alreadyUsed": "这条指令已经登记，请检查现有任务。"
        case "invalidRequest": "请检查文字和时限，不要发送口令或密钥。"
        case "cancelled": "已停止本次操作。"
        case "takeover": "已停止协助，请在 Mac 接管。"
        case "timeout": "已到时限，停止本次操作。"
        default: "桌面协助暂时不可用。"
        }
    }
}

struct DesktopReport: Decodable {
    struct Record: Decodable, Identifiable {
        let id: String
        let reason: DesktopReason
        let created: Double
        let elapsed: Double?
        let issue: String?
        let closed, sent, forced: Bool?
        var result: DesktopEvent? {
            guard let elapsed, elapsed.isFinite, elapsed >= 0 else { return nil }
            return DesktopEvent(phase: .ended, issue: issue, closed: closed, sent: sent, forced: forced)
        }
        var explanation: String {
            result?.summary ?? "正在进行"
        }
    }
    let status: String
    let history: [Record]
}

@MainActor
final class DesktopConnection: ObservableObject {
    @Published private(set) var phase: DesktopEvent.Phase?
    @Published private(set) var result: DesktopEvent?
    @Published private(set) var until: Date?
    private var socket: URLSessionWebSocketTask?
    private var pulse: Task<Void, Never>?
    private var listener: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private let defaults: UserDefaults
    private var outstanding: (key: String, id: String)?
    var running: Bool { phase != nil }

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    static func key(for device: Device) -> String {
        "workspace.desktop.exit.\(device.id).\(device.client)"
    }

    // Only an opaque nonce survives suspension. Never persist or replay the instruction.
    func reconcile(_ device: Device) async {
        let key = Self.key(for: device)
        guard !running, let id = defaults.string(forKey: key) else { return }
        outstanding = (key, id)
        result = .uncertain
        guard device.role == "primary", Set(device.grants).isSuperset(of: ["screen", "skydive"]),
              UUID(uuidString: id)?.uuidString.lowercased() == id, let node = try? Node(device) else { return }
        for attempt in 0..<15 {
            if attempt > 0 {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
            guard !Task.isCancelled, !running, outstanding?.id == id, defaults.string(forKey: key) == id else { return }
            do {
                let record: DesktopReport.Record = try await node.get("skydive/runs/\(id)")
                guard !Task.isCancelled, record.id == id, !running, outstanding?.id == id,
                      defaults.string(forKey: key) == id else { return }
                guard let confirmed = record.result else { continue }
                end(confirmed)
                return
            } catch {
                // Allow a racing registration to finish. If still unreachable, keep the warning.
                if attempt > 0 { return }
            }
        }
    }

    func start(_ request: DesktopRequest, device: Device) {
        guard !running, request.valid, device.role == "primary", device.grants.contains("screen"),
              device.grants.contains("skydive") else { return }
        let key = Self.key(for: device)
        guard defaults.string(forKey: key) == nil else { return }
        do {
            let connection = try Node(device).stream("skydive/run")
            let body = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
            outstanding = (key, request.id)
            defaults.set(request.id, forKey: key)
            socket = connection
            result = nil
            phase = .opening
            until = Date.now.addingTimeInterval(Double(request.seconds))
            connection.maximumMessageSize = 2048
            connection.resume()
            listener = Task { [weak self] in
                do {
                    try Task.checkCancellation()
                    try await connection.send(.string(body))
                    while !Task.isCancelled {
                        guard case let .string(text) = try await connection.receive() else { throw NodeError.reply }
                        let event = try JSONDecoder().decode(DesktopEvent.self, from: Data(text.utf8))
                        guard let self, self.socket === connection else { return }
                        if event.phase == .ended { self.end(event); return }
                        if self.phase != .closing { self.phase = event.phase }
                    }
                } catch { if self?.socket === connection { self?.disconnect() } }
            }
            pulse = Task { [weak self] in
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: .seconds(1))
                        guard self?.socket === connection else { return }
                        try await connection.send(.string("watch"))
                    } catch {
                        if !Task.isCancelled && self?.socket === connection { self?.disconnect() }
                        return
                    }
                }
            }
            watchdog = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(request.seconds + 15)) } catch { return }
                if self?.socket === connection { self?.disconnect() }
            }
        } catch { result = .init(phase: .ended, issue: "unavailable", closed: nil, sent: false, forced: nil) }
    }

    func stop(takeover: Bool) {
        guard let connection = socket, phase != .closing else { return }
        phase = .closing
        pulse?.cancel()
        Task { [weak self] in
            do { try await connection.send(.string(takeover ? "takeover" : "cancel")) }
            catch { if self?.socket === connection { self?.disconnect() } }
        }
    }

    func clear() {
        guard !running else { return }
        forgetReceipt()
        result = nil
    }
    func disconnect() { if socket != nil { end(.uncertain) } }

    private func forgetReceipt() {
        if let outstanding, defaults.string(forKey: outstanding.key) == outstanding.id {
            defaults.removeObject(forKey: outstanding.key)
        }
        outstanding = nil
    }

    private func end(_ event: DesktopEvent) {
        pulse?.cancel()
        listener?.cancel()
        watchdog?.cancel()
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        phase = nil
        until = nil
        result = event
        if !event.requiresCheck { forgetReceipt() }
    }
}
