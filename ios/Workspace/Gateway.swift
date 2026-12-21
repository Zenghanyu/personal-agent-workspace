import Foundation
import Security

enum GatewayError: LocalizedError {
    case address, authorization, storage, invalidReply
    case server(Int)

    var errorDescription: String? {
        switch self {
        case .address: "请输入网关的 HTTPS 地址"
        case .authorization: "网关拒绝访问，请检查令牌"
        case .storage: "无法访问钥匙串"
        case .invalidReply: "网关响应格式异常"
        case .server(let code): "网关请求失败（\(code)）"
        }
    }
}

struct Gateway {
    let url: URL

    init(_ address: String) throws {
        guard let url = URL(string: address), let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              ["", "/"].contains(url.path),
              url.scheme == "https" || (url.scheme == "http" && host == "127.0.0.1")
        else { throw GatewayError.address }
        self.url = url
    }

    func token() throws -> String { try Credential(account: url.absoluteString).read() }
    func save(_ token: String) throws { try Credential(account: url.absoluteString).save(token) }
}

struct Credential {
    let account: String
    private var key: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "app.personalagent.workspace",
         kSecAttrAccount as String: account]
    }

    func save(_ token: String) throws {
        let data = [kSecValueData as String: Data(token.utf8),
                    kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly] as [String: Any]
        let status = SecItemUpdate(key as CFDictionary, data as CFDictionary)
        if status == errSecItemNotFound {
            guard SecItemAdd(key.merging(data) { _, new in new } as CFDictionary, nil) == errSecSuccess
            else { throw GatewayError.storage }
        } else if status != errSecSuccess { throw GatewayError.storage }
    }

    func remove() throws {
        let status = SecItemDelete(key as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound { throw GatewayError.storage }
    }

    func read() throws -> String {
        var query = key
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, let value = String(data: data, encoding: .utf8)
        else { throw GatewayError.storage }
        return value
    }
}

extension Gateway {
    func request(_ path: String, bearer: String, body: Data? = nil) async throws -> Data {
        var request = URLRequest(url: url.appending(path: path))
        request.timeoutInterval = body == nil ? 12 : 180
        request.httpMethod = body == nil ? "GET" : "POST"
        request.httpBody = body
        request.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let session = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw GatewayError.invalidReply }
        switch http.statusCode {
        case 200: return data
        case 401, 403: throw GatewayError.authorization
        default: throw GatewayError.server(http.statusCode)
        }
    }

    func verify(_ token: String) async throws {
        let data = try await request("v1/models", bearer: token)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["data"] is [Any] else { throw GatewayError.invalidReply }
    }

    func send(_ prompt: String, thread: String) async throws -> String {
        let body = try JSONSerialization.data(withJSONObject: [
            "model": "openclaw:main", "user": thread,
            "messages": [["role": "user", "content": prompt]]
        ])
        let data = try await request("v1/chat/completions", bearer: token(), body: body)
        struct Reply: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable { let content: String }
                let message: Message
            }
            let choices: [Choice]
        }
        guard let reply = try JSONDecoder().decode(Reply.self, from: data).choices.first
        else { throw GatewayError.invalidReply }
        return reply.message.content
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
