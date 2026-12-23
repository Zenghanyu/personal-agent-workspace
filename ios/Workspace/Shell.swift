import Foundation

struct Shell: Codable, Identifiable, Hashable {
    let id, title: String
    let project: String?
    let created: Double
    let attached, alive: Bool
}

/// Exists only while the page for one paired terminal is alive.
struct TerminalDraft {
    static let limit = 16 * 1024
    private(set) var text = ""
    private(set) var pending: UUID?
    private(set) var needsReview = false
    private(set) var sent = false

    var issue: String? {
        guard text.utf8.count <= Self.limit else { return "内容超过 16 KB，请缩短后再输入。" }
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 10, 13, 0x85, 0x2028, 0x2029:
                return "每次只能输入一行，请先删除换行。"
            case 0...31, 0x7f...0x9f, 0x202a...0x202e, 0x2066...0x2069:
                return "内容包含控制字符，请检查后再输入。"
            default: continue
            }
        }
        return nil
    }

    var canSend: Bool { pending == nil && !needsReview && !text.isEmpty && issue == nil }

    mutating func edit(_ value: String) {
        guard pending == nil else { return }
        text = value
        sent = false
        if text.isEmpty { needsReview = false }
    }

    mutating func prepare(enter: Bool) -> (id: UUID, bytes: Data)? {
        guard canSend else { return nil }
        let id = UUID()
        pending = id
        var bytes = Data(text.utf8)
        if enter { bytes.append(13) }
        return (id, bytes)
    }

    mutating func didWrite(_ id: UUID) {
        guard pending == id else { return }
        pending = nil
        text = ""
        sent = true
    }

    mutating func disconnected() {
        sent = false
        if pending != nil {
            pending = nil
            needsReview = true
        }
    }

    mutating func checkedTerminal() { needsReview = false }
}

struct WindowSize: Codable, Equatable {
    let cols, rows: Int

    init(cols: Int, rows: Int) {
        self.cols = min(500, max(10, cols))
        self.rows = min(200, max(3, rows))
    }

    var message: URLSessionWebSocketTask.Message {
        .string("{\"cols\":\(cols),\"rows\":\(rows)}")
    }
}

extension Node {
    func listShells() async throws -> [Shell] { try await get("terminals") }

    func createShell(title: String, project: String? = nil) async throws -> Shell {
        struct Body: Encodable {
            let title: String
            let project: String?
            let cols = 80
            let rows = 24
        }
        return try await post("terminals", Body(title: title, project: project))
    }

    func stream(_ path: String, query: [URLQueryItem] = []) throws -> URLSessionWebSocketTask {
        var socketRequest = request(path, query: query)
        guard let url = socketRequest.url, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { throw NodeError.reply }
        parts.scheme = "wss"
        guard let target = parts.url, target.host == base.host, target.port == base.port else { throw NodeError.identity }
        socketRequest.url = target
        socketRequest.timeoutInterval = 20
        return session.webSocketTask(with: socketRequest)
    }

    func connect(_ shell: Shell, size: WindowSize) throws -> URLSessionWebSocketTask {
        let socket = try stream("terminals/\(shell.id)/stream", query: [
            URLQueryItem(name: "cols", value: String(size.cols)), URLQueryItem(name: "rows", value: String(size.rows))
        ])
        socket.maximumMessageSize = 256 * 1024
        socket.resume()
        return socket
    }

    func scrollback(_ shell: Shell) async throws -> String {
        struct Reply: Decodable { let text: String }
        let reply: Reply = try await get("terminals/\(shell.id)/history")
        return reply.text
    }
}
