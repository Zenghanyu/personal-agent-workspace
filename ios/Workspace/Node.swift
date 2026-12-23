import CryptoKit
import Foundation
import Security

enum NodeError: LocalizedError {
    case invite, duplicate, identity, expired, unauthorized, forbidden, offline, reply, integrity
    case grantsChanged, cannotConnect, timedOut, endpointConflict
    case response(Int, String)

    static func connection(_ code: URLError.Code) -> NodeError {
        switch code {
        case .cancelled, .userCancelledAuthentication, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .secureConnectionFailed: .identity
        case .cannotConnectToHost: .cannotConnect
        case .timedOut: .timedOut
        default: .offline
        }
    }

    var errorDescription: String? {
        switch self {
        case .invite: "配对信息不完整。请扫描设备生成的二维码，或粘贴完整的配对信息。"
        case .duplicate: "此设备已配对。需要修改权限时，可在电脑端调整现有配对。"
        case .endpointConflict: "此地址已有另一份配对，证书不同。请先保留原配对，在电脑端打开原节点目录并核对指纹。"
        case .identity: "设备证书或身份不匹配，已停止连接。请保留配对，核对电脑端的节点目录和证书指纹。"
        case .expired: "配对码已过期或已使用。请在设备上生成新码。"
        case .unauthorized: "授权已撤销，请重新配对。"
        case .forbidden: "此次配对没有授予该权限。"
        case .grantsChanged: "设备返回的权限和配对码不一致。请核对权限后生成新码。"
        case .cannotConnect: "连不上这台设备的 Workspace 服务。请确认原服务已启动，地址和端口与配对时一致。"
        case .timedOut: "设备响应超时。请检查设备是否休眠、两端是否仍在同一个 Tailscale 网络。"
        case .offline: "连接失败。请在 iPhone 设置中允许 Workspace 联网，并确认两端已连接同一个 Tailscale 网络，设备服务正在运行。"
        case .reply: "设备返回的内容不完整。"
        case .integrity: "文件校验失败，请重新下载。"
        case .response(let code, _): "设备暂时无法处理请求（\(code)）。"
        }
    }
}

struct NodeAddress: Codable, Hashable, Sendable {
    let endpoint: String
    let pin: String

    /// Matches the two groups shown on the desktop. TLS still checks the full pin.
    var displayedFingerprint: String { "\(pin.prefix(12))…\(pin.suffix(12))" }

    func checkedURL() throws -> URL {
        guard let url = URL(string: endpoint), let host = url.host, let port = url.port,
              (1024...65535).contains(port), endpoint == "https://\(host):\(port)",
              pin.utf8.count == 64, pin.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw NodeError.invite }
        let bytes = host.split(separator: ".").compactMap { UInt8($0) }
        guard bytes.count == 4, bytes.map(String.init).joined(separator: ".") == host,
              host == "127.0.0.1" || (bytes[0] == 100 && (64...127).contains(bytes[1]))
        else { throw NodeError.invite }
        return url
    }
}

struct Invitation: Decodable, Sendable {
    let version: Int
    let endpoint, pin, code, name: String
    let grants: [String]?
    var address: NodeAddress { .init(endpoint: endpoint, pin: pin) }

    static func parse(_ text: String) throws -> Invitation {
        guard text.utf8.count < 2048, let invite = try? JSONDecoder().decode(Self.self, from: Data(text.utf8)),
              invite.version == 1, (1...80).contains(invite.name.count),
              invite.code.utf8.count == 43, invite.code.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") })
        else { throw NodeError.invite }
        _ = try invite.address.checkedURL()
        if let grants = invite.grants {
            guard Set(grants).count == grants.count,
                  !grants.contains("skydive") || grants.contains("screen"),
                  !grants.contains("resume") || grants.contains("sessions"),
                  !grants.contains("replies") || grants.contains("sessions"),
                  grants.allSatisfy({ Device.capabilities[$0] != nil })
            else { throw NodeError.invite }
        }
        return invite
    }
}

struct Device: Codable, Identifiable, Hashable, Sendable {
    static let capabilities = [
        "replies": "查看项目会话最近的公开回复",
        "chat": "智能体对话", "sessions": "发现会话", "resume": "接续工作", "terminal": "交互终端",
        "screen": "观看屏幕", "files": "浏览与下载", "upload": "上传文件", "preview": "网页预览",
        "skydive": "在观看画面时请求 Skydive 操作主电脑",
        "monitor": "只读查看进程、已配置服务与日志",
        "review": "处理电脑端 Agent 的授权和提问"
    ]
    let id, pairingName, role, platform, client: String
    let address: NodeAddress
    var grants: [String]
    var group = ""
    var tags: [String] = []
    var alias: String?
    private var qualifier: String?

    // The v1 "name" always remains the name supplied at enrollment. An older
    // app must never mistake an iPhone display preference for a node identity.
    enum CodingKeys: String, CodingKey {
        case id, pairingName = "name", role, platform, client, address, grants, group, tags, alias
    }

    init(id: String, name: String, role: String, platform: String, client: String, address: NodeAddress,
         grants: [String], group: String = "", tags: [String] = []) {
        self.id = id
        self.pairingName = name
        self.role = role
        self.platform = platform
        self.client = client
        self.address = address
        self.grants = grants
        self.group = group
        self.tags = tags
    }

    var name: String { (alias ?? pairingName) + (qualifier.map { " · " + $0 } ?? "") }
    var searchNames: [String] { pairingName == name ? [name] : [name, pairingName] }

    func samePairing(as other: Device) -> Bool {
        id == other.id && client == other.client && address == other.address
    }

    static func nameKey(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    // Recompute on load, pairing, editing and removal. Even after one of two
    // identical nodes is renamed, its original name is still ambiguous.
    static func labeled(_ devices: [Device]) -> [Device] {
        let keys = devices.map { Set([$0.pairingName, $0.alias].compactMap { $0 }.map(nameKey)) }
        let owners = Dictionary(grouping: keys.flatMap { $0 }, by: { $0 })
        var used = Set(owners.keys)
        return devices.map { item in
            var device = item
            device.qualifier = nil
            let base = nameKey(item.alias ?? item.pairingName)
            if (owners[base]?.count ?? 0) > 1 {
                let suffix = item.pairedPhoneSuffix
                device.qualifier = suffix
                var index = 1
                while !used.insert(nameKey(device.name)).inserted {
                    index += 1
                    device.qualifier = "\(suffix) (\(index))"
                }
            }
            return device
        }
    }

    var credential: Credential { Credential(account: "paw:\(id):\(client)") }
    var pairedPhoneSuffix: String { String(client.suffix(6)) }
    var label: String {
        switch role {
        case "host": "智能体主机"
        case "primary": "主设备"
        default: "副设备"
        }
    }
    var icon: String {
        if role == "host" { return "server.rack" }
        switch platform {
        case "Darwin": return "laptopcomputer"
        case "Windows": return "pc"
        default: return "desktopcomputer"
        }
    }
}

struct DeviceStatus: Codable, Sendable {
    let id, name, role, platform: String
    let version: Int
    let grants: [String]
    let timestamp, cpu, memory, disk, uptime: Double
    let freeBytes: Int64
    let projects: [String]
    var pushEnvironment: String? = nil
    var pushSubscribed: Bool? = nil
    var bark: BarkStatus? = nil
    var taskFiles: Bool? = nil
    var sessionVersionCheck: Bool? = nil
    var cacheReceiver: Bool? = nil
    var cacheTargets: [String]? = nil
    var transferRecovery: Bool? = nil
    var pendingUploads: Bool? = nil
    var peerSetup: Bool? = nil
    var assistantSettings: Bool? = nil
    var planHost: Bool? = nil
    var planScheduling: Bool? = nil
    var planTriggers: Bool? = nil
    var planSessionVersionCheck: Bool? = nil
    var planTargets: [String]? = nil
}

struct Enrollment: Decodable {
    let id, device, token: String
    let grants: [String]
}

private final class PinDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let host: String
    let pin: String
    private let lock = NSLock()
    private var verifiedLeaf: Data?

    func publicCertificate() -> Data? { lock.withLock { verifiedLeaf } }

    init(host: String, pin: String) {
        self.host = host
        self.pin = pin
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              space.host == host, let trust = space.serverTrust,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first,
              SHA256.hash(data: SecCertificateCopyData(leaf) as Data).map({ String(format: "%02x", $0) }).joined() == pin,
              SecTrustSetAnchorCertificates(trust, [leaf] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil)
        else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        lock.withLock { verifiedLeaf = SecCertificateCopyData(leaf) as Data }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

// Pool transports only. Tokens stay on individual requests and never enter the pool.
private final class NodeTransport: Sendable {
    private static let pool: NSCache<NSString, NodeTransport> = {
        let cache = NSCache<NSString, NodeTransport>()
        cache.countLimit = 24
        return cache
    }()

    static func acquire(_ address: NodeAddress, base: URL, enrolling: Bool) -> NodeTransport {
        let key = (address.endpoint + "#" + address.pin) as NSString
        if !enrolling, let existing = pool.object(forKey: key) { return existing }
        let transport = NodeTransport(base: base, pin: address.pin, enrolling: enrolling)
        if !enrolling { pool.setObject(transport, forKey: key) }
        return transport
    }

    static func forget(_ address: NodeAddress) {
        pool.removeObject(forKey: (address.endpoint + "#" + address.pin) as NSString)
    }

    let session: URLSession

    private init(base: URL, pin: String, enrolling: Bool) {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.tlsMinimumSupportedProtocolVersion = .TLSv12
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 20
        // The first network request can trigger an iOS network permission sheet.
        // Keep only enrollment waiting, with a finite deadline. Polling must fail quickly.
        config.waitsForConnectivity = enrolling
        config.timeoutIntervalForResource = enrolling ? 35 : 3600
        self.session = URLSession(configuration: config, delegate: PinDelegate(host: base.host!, pin: pin),
                                  delegateQueue: nil)
    }

    deinit { session.finishTasksAndInvalidate() }
}

final class Node: Sendable {
    let base: URL
    private let transport: NodeTransport
    private let bearer: String?
    var session: URLSession { transport.session }

    init(_ address: NodeAddress, token: String? = nil) throws {
        let base = try address.checkedURL()
        self.base = base
        self.transport = NodeTransport.acquire(address, base: base, enrolling: token == nil)
        self.bearer = token
    }

    convenience init(_ device: Device) throws {
        try self.init(device.address, token: device.credential.read())
    }

    static func forgetConnections(to address: NodeAddress) { NodeTransport.forget(address) }

    func request(_ path: String, method: String = "GET", query: [URLQueryItem] = []) -> URLRequest {
        let url = base.appending(path: "api").appending(path: path)
        var request = URLRequest(url: query.isEmpty ? url : url.appending(queryItems: query))
        request.httpMethod = method
        if let bearer { request.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization") }
        return request
    }

    func validate(_ response: URLResponse, _ data: Data = Data()) throws {
        guard let response = response as? HTTPURLResponse else { throw NodeError.reply }
        switch response.statusCode {
        case 200...299: return
        case 401: throw bearer == nil ? NodeError.expired : NodeError.unauthorized
        case 403: throw NodeError.forbidden
        default:
            let reason = (try? JSONDecoder().decode([String: String].self, from: data))?["detail"] ?? ""
            throw NodeError.response(response.statusCode, reason)
        }
    }

    func execute(_ request: URLRequest) async throws -> Data {
        do {
            let (data, response) = try await session.data(for: request)
            try validate(response, data)
            return data
        } catch let error as URLError {
            if Task.isCancelled { throw CancellationError() }
            throw NodeError.connection(error.code)
        }
    }

    func get<T: Decodable>(_ path: String, query: [URLQueryItem] = []) async throws -> T {
        try JSONDecoder().decode(T.self, from: await execute(request(path, query: query)))
    }

    func post<T: Decodable>(_ path: String, _ body: some Encodable) async throws -> T {
        var request = request(path, method: "POST")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        return try JSONDecoder().decode(T.self, from: await execute(request))
    }

    func delete(_ path: String) async throws {
        _ = try await execute(request(path, method: "DELETE"))
    }

    func status() async throws -> DeviceStatus { try await get("status") }

    /// Only return the public leaf from a successful, pinned connection to this pairing.
    func publicPeer(_ device: Device, purpose: LinkPurpose) async throws -> LinkIdentity {
        guard try device.address.checkedURL() == base else { throw NodeError.identity }
        let current = try await status()
        guard purpose.supports(device, current),
              let delegate = session.delegate as? PinDelegate, delegate.pin == device.address.pin,
              let leaf = delegate.publicCertificate() else { throw NodeError.identity }
        return try LinkIdentity(device, certificate: leaf)
    }

    static func enroll(_ invite: Invitation, name: String) async throws -> (Device, String, DeviceStatus) {
        let registration: Enrollment = try await Node(invite.address).post("pair", ["code": invite.code, "name": name])
        let node = try Node(invite.address, token: registration.token)
        do {
            if registration.grants.contains("skydive") && invite.grants == nil { throw NodeError.grantsChanged }
            if let grants = invite.grants, Set(registration.grants) != Set(grants) {
                throw NodeError.grantsChanged
            }
            let status = try await node.status()
            guard Set(status.grants).isSubset(of: registration.grants) else { throw NodeError.grantsChanged }
            guard registration.device == status.id, status.version == 1, UUID(uuidString: status.id) != nil
            else { throw NodeError.identity }
            let device = Device(id: status.id, name: status.name, role: status.role, platform: status.platform,
                                client: registration.id, address: invite.address, grants: status.grants)
            return (device, registration.token, status)
        } catch {
            try? await node.delete("pair")
            throw error
        }
    }
}
