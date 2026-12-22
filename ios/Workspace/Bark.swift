import CryptoKit
import SwiftUI

struct BarkTicket: Codable, Equatable, Sendable {
    let ticket: String
    let expires: Double
    var valid: Bool { expires > Date().timeIntervalSince1970 && BarkLink.isHex(ticket, length: 24) }
}

struct BarkStatus: Codable, Equatable, Sendable {
    let active, paused: Bool
    let pending: BarkTicket?
    let expires: Double?
    var resultMode: String? = nil
    var results: BarkResults? { resultMode.flatMap(BarkResults.init(rawValue:)) }
    var planMode: String? = nil
    var plans: BarkPlans? { planMode.flatMap(BarkPlans.init(rawValue:)) }
}

enum BarkPlans: String, CaseIterable, Sendable {
    case off, important, all

    var label: String {
        switch self {
        case .off: "关闭"
        case .important: "仅受阻和到期"
        case .all: "受阻、到期和完成"
        }
    }

    func includes(_ phase: String) -> Bool {
        self != .off && (phase == "attention" || phase == "expired" || (phase == "completed" && self == .all))
    }
}

enum BarkResults: String, CaseIterable, Sendable {
    case off, important, all

    var label: String {
        switch self {
        case .off: "关闭"
        case .important: "仅成品和异常"
        case .all: "全部任务结果"
        }
    }

    func includes(_ item: WorkItem) -> Bool {
        guard self != .off && ["completed", "failed", "interrupted"].contains(item.state) else { return false }
        return self == .all || item.state != "completed" || item.publishedFiles || item.output == "unavailable"
    }
}

enum BarkKey {
    private static let base = "https://api.day.app/"

    /// Recognize only the text printed by Bark's GET example. Never interpret a shell command.
    private static func candidate(_ input: String) -> String? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= 4096, text.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        var url = text[...]
        if text.hasPrefix("curl ") {
            url = text.dropFirst(text.hasPrefix("curl -X GET ") ? 12 : 5)
            if let quote = url.first, quote == "'" || quote == "\"" {
                guard url.count > 2, url.last == quote else { return nil }
                url = url.dropFirst().dropLast()
                guard !url.contains(quote) else { return nil }
            } else if url.contains(where: \.isWhitespace) { return nil }
            guard url.hasPrefix(base) else { return nil }
        }
        if url.hasPrefix(base) {
            return String(url.dropFirst(base.count).prefix { !"/?#".contains($0) })
        }
        return text
    }

    static func placeholder(_ input: String) -> Bool {
        guard let key = candidate(input)?.lowercased() else { return false }
        return ["your_key", "yourkey", "your_device_key", "yourdevicekey"].contains(key)
    }

    static func parse(_ input: String) -> String? {
        guard let value = candidate(input), !placeholder(value) else { return nil }
        guard (8...128).contains(value.utf8.count),
              value.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                                      (97...122).contains($0) || $0 == 45 || $0 == 95 }) else { return nil }
        return value
    }
}

enum BarkLink: Equatable {
    case verify(ticket: String, code: String)
    case request(RequestRoute)

    static func isHex(_ input: String, length: Int) -> Bool {
        input.utf8.count == length && input.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func marker(_ route: RequestRoute) -> String {
        SHA256.hash(data: Data(route.key.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    init?(_ url: URL, clients: [String]) {
        guard url.absoluteString.utf8.count < 180, url.scheme == "paw-workspace",
              let host = url.host, url.user == nil, url.password == nil, url.port == nil,
              url.query == nil, url.fragment == nil else { return nil }
        let path = url.path.split(separator: "/").map(String.init)
        guard path.count == 2, url.absoluteString == "paw-workspace://\(host)/\(path[0])/\(path[1])" else { return nil }
        if host == "verify" {
            guard Self.isHex(path[0], length: 24), path[1].utf8.count == 6,
                  path[1].utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            self = .verify(ticket: path[0], code: path[1])
            return
        }
        guard let kind = RequestRoute.Kind(rawValue: host), [.job, .review, .result, .plan].contains(kind),
              let uuid = UUID(uuidString: path[0]), uuid.uuidString.lowercased() == path[0],
              Self.isHex(path[1], length: 64) else { return nil }
        for client in clients {
            let route = RequestRoute(client: client, kind: kind, id: path[0])
            if Self.marker(route) == path[1] { self = .request(route); return }
        }
        return nil
    }
}

extension Node {
    func startBark(key: String) async throws -> BarkTicket {
        guard BarkKey.parse(key) == key else { throw NodeError.reply }
        let result: BarkTicket = try await post("notifications/bark/start", ["key": key])
        guard result.valid else { throw NodeError.reply }
        return result
    }

    func confirmBark(ticket: String, code: String) async throws {
        struct Receipt: Decodable { let registered: Bool }
        let reply: Receipt = try await post("notifications/bark/confirm", ["ticket": ticket, "code": code])
        guard reply.registered else { throw NodeError.reply }
    }

    func markVisible(_ routes: [RequestRoute]) async throws {
        struct Receipt: Decodable { let recorded: Bool }
        let items = routes.prefix(64).map { ["kind": $0.kind.rawValue, "id": $0.id] }
        let _: Receipt = try await post("notifications/bark/seen", ["items": items])
    }

    func barkResults(_ mode: BarkResults) async throws {
        struct Receipt: Decodable { let mode: String }
        let reply: Receipt = try await post("notifications/bark/results", ["mode": mode.rawValue])
        guard reply.mode == mode.rawValue else { throw NodeError.reply }
    }

    func barkPlans(_ mode: BarkPlans) async throws {
        struct Receipt: Decodable { let mode: String }
        let reply: Receipt = try await post("notifications/bark/plans", ["mode": mode.rawValue])
        guard reply.mode == mode.rawValue else { throw NodeError.reply }
    }
}

extension Fleet {
    static func describeBarkFailure(_ error: Error) -> String {
        guard case NodeError.response(_, let code) = error else { return error.localizedDescription }
        switch code {
        case "bark_incorrect_code": return "验证码不正确，请核对最近一条 Bark 绑定通知。"
        case "bark_challenge_expired": return "验证已过期，请重新发送测试通知。"
        case "bark_rate_limit": return "发送过于频繁，请稍后再试。"
        case "bark_unavailable": return "设备尚未开启 Bark。"
        case "bark_not_bound": return "绑定已过期，请重新绑定这台设备。"
        case "bark_rejected": return "Bark 未接受这次请求，请重新复制默认服务器的推送地址。"
        case "bark_unreachable": return "当前设备连接 Bark 失败，请稍后重试。"
        case "push_conflict": return "这台设备已有 Apple 远程推送，请先关闭再绑定 Bark。"
        default: return "绑定未完成，请核对设备连接。"
        }
    }

    func handleBark(_ link: BarkLink) async {
        guard case .verify(let ticket, let code) = link else { return }
        // A tap can arrive while the original POST is returning from the paired computer.
        if let pending = barkRegistration { await pending.value }
        guard let device = devices.first(where: { barkTicket(for: $0)?.ticket == ticket }) else { return }
        await confirmBark(ticket: ticket, code: code, device: device)
    }

    func beginBark(key: String, on device: Device) {
        guard barkRegistration == nil, !barkVerifying, BarkKey.parse(key) == key,
              devices.contains(where: { $0.client == device.client }) else { return }
        barkMessage = nil
        barkRegistration = Task {
            defer { barkRegistration = nil }
            do {
                let ticket = try await Node(device).startBark(key: key)
                guard devices.contains(where: { $0.client == device.client }) else { return }
                setBarkTicket(ticket, for: device)
                barkMessage = "测试通知已提交，请到 Bark 查看。"
            } catch { barkMessage = Self.describeBarkFailure(error) }
        }
    }

    func confirmBark(ticket: String, code: String, device: Device) async {
        guard devices.contains(where: { $0.client == device.client }), barkTicket(for: device)?.ticket == ticket,
              !barkVerifying else { return }
        barkVerifying = true
        defer { barkVerifying = false }
        do {
            try await Node(device).confirmBark(ticket: ticket, code: code)
            setBarkTicket(nil, for: device)
            try? await verifyConnection(to: device)
            barkMessage = "\(device.name) 已开启 Bark 后台提醒"
            receipt = barkMessage.map(AssistantReceipt.confirmed)
        } catch {
            barkMessage = Self.describeBarkFailure(error)
            if case NodeError.response(_, "bark_challenge_expired") = error { setBarkTicket(nil, for: device) }
        }
    }

    var barkVisibleRoutes: [RequestRoute] {
        let pending = requests.map(\.id)
        let recent: [RequestRoute] = jobs.compactMap { job in
            guard let status = online[job.device.id], let bark = status.bark, bark.active,
                  bark.results?.includes(job.item) == true,
                  job.item.updated >= status.timestamp - 300 else { return nil }
            return RequestRoute(client: job.device.client, kind: .result, id: job.item.id)
        }
        return pending + recent
    }

    func markBarkVisible(_ routes: [RequestRoute]) async {
        await withTaskGroup(of: Void.self) { group in
            for device in devices where online[device.id]?.bark?.active == true {
                let items = routes.filter { $0.client == device.client }
                guard !items.isEmpty else { continue }
                group.addTask { try? await Node(device).markVisible(items) }
            }
        }
    }
}

struct BarkVisibility: Equatable {
    let active: Bool
    let routes: [RequestRoute]
}
