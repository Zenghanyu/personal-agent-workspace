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
}

enum BarkKey {
    /// Accept a raw key or an example URL copied from Bark. Never send to a user-supplied origin.
    static func parse(_ input: String) -> String? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= 4096, text.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        let value: String
        if text.hasPrefix("https://api.day.app/") {
            let key = text.dropFirst("https://api.day.app/".count).prefix { !"/?#".contains($0) }
            value = String(key)
        } else {
            value = text
        }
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
        guard let kind = RequestRoute.Kind(rawValue: host), [.job, .review].contains(kind),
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
}

extension Fleet {
    static func describeBarkFailure(_ error: Error) -> String {
        guard case NodeError.response(_, let code) = error else { return error.localizedDescription }
        switch code {
        case "bark_incorrect_code": return "验证码不正确，请核对最近一条 Bark 绑定通知。"
        case "bark_challenge_expired": return "验证已过期，请重新发送测试通知。"
        case "bark_rate_limit": return "发送过于频繁，请稍后再试。"
        case "bark_unavailable": return "设备尚未开启 Bark。"
        case "bark_rejected": return "Bark 未接受这次请求，请重新复制默认服务器的推送地址。"
        case "bark_unreachable": return "当前设备连接 Bark 失败，请稍后重试。"
        case "push_conflict": return "这台设备已有 Apple 远程推送，请先关闭再绑定 Bark。"
        default: return "绑定未完成，请核对设备连接。"
        }
    }

    func handleBark(_ link: BarkLink) async {
        guard case .verify(let ticket, let code) = link,
              let device = devices.first(where: { barkTicket(for: $0)?.ticket == ticket }) else { return }
        await confirmBark(ticket: ticket, code: code, device: device)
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
            receipt = barkMessage
        } catch {
            barkMessage = Self.describeBarkFailure(error)
            if case NodeError.response(_, "bark_challenge_expired") = error { setBarkTicket(nil, for: device) }
        }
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
