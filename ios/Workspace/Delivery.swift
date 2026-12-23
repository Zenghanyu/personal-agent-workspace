import CryptoKit
import Foundation

struct Delivery: Identifiable, Codable, Hashable, Sendable {
    let id, name, sha256: String
    let size: Int64
    let modified: TimeInterval
    var job: String? = nil
    var project: String? = nil
    var tool: String? = nil
    var published: TimeInterval? = nil
    var cache: CachedOrigin? = nil

    var origin: String? {
        guard let project, let tool else { return nil }
        return project + " · " + tool
    }

    var byteLabel: String { ByteCountFormatter.string(fromByteCount: size, countStyle: .file) }

    func noticeRoute(for device: Device) -> RequestRoute {
        let marker = SHA256.hash(data: Data("\(device.client).\(id)".utf8))
        return RequestRoute(client: device.client, kind: .delivery,
                            id: marker.map { String(format: "%02x", $0) }.joined())
    }

    func validate() throws {
        func digest(_ value: String) -> Bool {
            value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
        guard digest(id), digest(sha256), size >= 0, modified.isFinite,
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !name.hasPrefix("."), name.utf8.count <= 240,
              name.rangeOfCharacter(from: CharacterSet.controlCharacters.union(.init(charactersIn: "/\\:"))) == nil
        else { throw NodeError.reply }
        if let cache {
            guard job == nil, UUID(uuidString: cache.source)?.uuidString.lowercased() == cache.source,
                  digest(cache.original), cache.expires.isFinite, cache.expires > modified else { throw NodeError.reply }
        }
        if job != nil || project != nil || tool != nil || published != nil {
            guard let job, UUID(uuidString: job)?.uuidString.lowercased() == job,
                  let project, !project.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  project.utf8.count <= 1024, project.rangeOfCharacter(from: .controlCharacters) == nil,
                  let tool, ["Codex App", "Codex CLI", "Claude Code", "OMP", "DeepSeek Harness"].contains(tool),
                  let published, published.isFinite, published > 0 else { throw NodeError.reply }
        }
    }
}

extension Node {
    func deliveries() async throws -> [Delivery] {
        let files: [Delivery] = try await get("files")
        try DeliveryCatalog.check(files)
        return files
    }

    func chunk(_ file: Delivery, offset: Int64, length: Int) async throws -> Data {
        try file.validate()
        let request = request("files/" + file.id, query: [
            URLQueryItem(name: "offset", value: String(offset)),
            URLQueryItem(name: "length", value: String(length))
        ])
        let bytes = try await execute(request)
        guard bytes.count == length else { throw NodeError.integrity }
        return bytes
    }
}

actor Downloads {
    static let shared = Downloads(library: URL.applicationSupportDirectory.appending(
        path: "WorkspaceCatalogs", directoryHint: .isDirectory))
    static let chunkSize = 1_048_576
    private var inFlight = Set<URL>()
    private let cache: URL
    private let library: URL
    private let manager = FileManager.default

    init(cache: URL = URL.cachesDirectory.appending(path: "WorkspaceDownloads", directoryHint: .isDirectory),
         library: URL? = nil) {
        self.cache = cache
        self.library = library ?? cache.appending(path: "Catalogs", directoryHint: .isDirectory)
    }

    private func root(_ device: Device) -> URL {
        let label = SHA256.hash(data: Data(device.credential.account.utf8)).map { String(format: "%02x", $0) }.joined()
        return cache.appending(path: label, directoryHint: .isDirectory)
    }

    func clear(_ device: Device) {
        try? manager.removeItem(at: root(device))
        try? manager.removeItem(at: catalogFile(device))
    }

    private func catalogFile(_ device: Device) -> URL {
        library.appending(path: root(device).lastPathComponent + ".json", directoryHint: .notDirectory)
    }

    func catalog(_ device: Device) -> DeliveryCatalog? {
        let url = catalogFile(device)
        guard device.grants.contains("files"),
              let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 16 * 1024 * 1024,
              let data = try? Data(contentsOf: url),
              let index = try? JSONDecoder().decode(DeliveryCatalog.self, from: data),
              (try? DeliveryCatalog.check(index.files)) != nil else { return nil }
        return index
    }

    func remember(_ index: DeliveryCatalog, on device: Device) throws {
        guard device.grants.contains("files") else { throw NodeError.forbidden }
        try DeliveryCatalog.check(index.files)
        var folder = library
        try manager.createDirectory(at: folder, withIntermediateDirectories: true,
                                    attributes: [.protectionKey: FileProtectionType.complete])
        var options = URLResourceValues()
        options.isExcludedFromBackup = true
        try folder.setResourceValues(options)
        let bytes = try JSONEncoder().encode(index)
        guard bytes.count <= 16 * 1024 * 1024 else { throw NodeError.reply }
        try Task.checkCancellation()
        try bytes.write(to: catalogFile(device), options: [.atomic, .completeFileProtection])
    }

    func downloaded(_ file: Delivery, device: Device) -> Bool {
        guard device.grants.contains("files"), (try? file.validate()) != nil else { return false }
        let payload = directory(file, device: device).appending(path: ".payload")
        return manager.fileExists(atPath: payload.path)
    }

    private func directory(_ file: Delivery, device: Device) -> URL {
        root(device).appending(path: file.sha256, directoryHint: .isDirectory)
    }

    func partialSize(_ file: Delivery, device: Device) throws -> Int64 {
        try file.validate()
        let part = directory(file, device: device).appending(path: ".partial")
        return Int64((try? part.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }

    static func checksum(_ url: URL) throws -> String {
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        var hash = SHA256()
        while let bytes = try input.read(upToCount: chunkSize), !bytes.isEmpty {
            try Task.checkCancellation()
            hash.update(data: bytes)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func fetch(_ file: Delivery, device: Device, progress: @Sendable (Int64) async -> Void) async throws -> URL {
        try file.validate()
        guard device.grants.contains("files"), file.job == nil || device.hasTaskFileGrants else {
            throw NodeError.forbidden
        }
        let directory = directory(file, device: device)
        guard inFlight.insert(directory).inserted else { throw TransferError.inProgress }
        defer { inFlight.remove(directory) }
        let node = try Node(device)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                    attributes: [.protectionKey: FileProtectionType.complete])
        let destination = directory.appending(path: file.name, directoryHint: .notDirectory)
        let payload = directory.appending(path: ".payload")
        let partial = directory.appending(path: ".partial")

        if manager.fileExists(atPath: payload.path) {
            if try Self.checksum(payload) == file.sha256,
               try payload.resourceValues(forKeys: [.fileSizeKey]).fileSize == Int(exactly: file.size) {
                try materialize(payload, as: destination)
                await progress(file.size)
                return destination
            }
            try manager.removeItem(at: payload)
        }
        if !manager.fileExists(atPath: partial.path) {
            try Data().write(to: partial, options: [.withoutOverwriting, .completeFileProtection])
        }

        let output = try FileHandle(forWritingTo: partial)
        defer { try? output.close() }
        var offset = Int64(try output.seekToEnd())
        if offset > file.size {
            try output.truncate(atOffset: 0)
            offset = 0
        }
        await progress(offset)
        while offset < file.size {
            try Task.checkCancellation()
            let count = Int(min(Int64(Self.chunkSize), file.size - offset))
            let bytes = try await node.chunk(file, offset: offset, length: count)
            try Task.checkCancellation()
            try output.write(contentsOf: bytes)
            offset += Int64(count)
            await progress(offset)
        }
        try output.synchronize()
        try output.close()
        try Task.checkCancellation()
        guard try Self.checksum(partial) == file.sha256 else {
            try? manager.removeItem(at: partial)
            throw NodeError.integrity
        }
        try manager.moveItem(at: partial, to: payload)
        try materialize(payload, as: destination)
        return destination
    }

    private func materialize(_ source: URL, as destination: URL) throws {
        // Give Quick Look the original file extension without duplicating the file data.
        if manager.fileExists(atPath: destination.path) {
            try manager.removeItem(at: destination)
        }
        try manager.linkItem(at: source, to: destination)
    }
}

enum TransferError: LocalizedError {
    case inProgress, tooLarge, invalidSource, invalidName, sourceChanged
    var errorDescription: String? {
        switch self {
        case .inProgress: "同一份文件正在传输，请稍后再试。"
        case .tooLarge: "单次上传的文件不能超过 1 GiB。"
        case .invalidSource: "请从「文件」中选择一个普通文件。"
        case .invalidName: "请缩短文件名，避免以点开头或使用路径符号。"
        case .sourceChanged: "文件内容与上次不同，已保留原进度。请关闭后重新选择原文件。"
        }
    }

    static func explain(_ error: Error) -> String {
        switch error {
        case NodeError.response(409, "name_taken"): "已有同名文件，请改名后再发送。"
        case NodeError.response(409, "offset_mismatch"): "传输位置已变化，请重新连接后续传。"
        case NodeError.response(409, "upload_changed"): "上传进度已变化，请从最新列表重新选择。"
        case NodeError.response(404, "upload_missing"): "上传已过期、已移除或已交付，请刷新成果文件。"
        case NodeError.response(409, "upload_corrupt"): "暂存内容有误，请检查未完成的上传。"
        case NodeError.response(422, "upload_corrupt"): "文件校验不一致，未发布。请重新选择源文件。"
        case NodeError.response(429, "pending_limit"): "目标设备的待传文件已达到上限。"
        case NodeError.response(507, _): "目标设备剩余空间不足。"
        case NodeError.response(404, _), NodeError.response(409, "file_changed"):
            "文件已更新或移除。请返回并刷新列表。"
        case NodeError.offline: "连接已中断。网络恢复后可继续传输。"
        default: error.localizedDescription
        }
    }
}
