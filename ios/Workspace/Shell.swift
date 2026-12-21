import Foundation

struct Shell: Codable, Identifiable, Hashable {
    let id, title: String
    let project: String?
    let created: Double
    let attached, alive: Bool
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
