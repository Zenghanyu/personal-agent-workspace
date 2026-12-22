import Foundation

struct UploadDraft: Identifiable {
    let id = UUID()
    let url: URL
    let device: Device
}

struct UploadOffer: Encodable {
    let name, sha256: String
    let size: Int64
}

struct UploadCursor: Decodable, Sendable {
    let id: String
    let offset: Int64
    let complete: Bool

    func check(size: Int64, previous: UploadCursor? = nil, added: Int64 = 0) throws {
        guard id.utf8.count == 64,
              id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              offset >= 0 && offset <= size,
              !complete || offset == size
        else { throw NodeError.reply }
        if let previous {
            guard previous.id == id, previous.offset + added == offset else { throw NodeError.reply }
        }
    }
}

extension Node {
    func sendPart(id: String, offset: Int64, bytes: Data) async throws -> UploadCursor {
        var req = request("uploads/\(id)/parts", method: "POST",
                          query: [URLQueryItem(name: "offset", value: String(offset))])
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.httpBody = bytes
        return try JSONDecoder().decode(UploadCursor.self, from: await execute(req))
    }
}

enum Uploads {
    static let maxSize: Int64 = 1_073_741_824
    static let chunkSize = 262_144

    static func send(_ url: URL, name: String, device: Device,
                     progress: @Sendable (UploadCursor, Int64) async -> Void) async throws {
        guard device.grants.contains("files"), device.grants.contains("upload") else { throw NodeError.forbidden }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard url.isFileURL, info.isRegularFile == true, info.isSymbolicLink != true,
              let count = info.fileSize, count >= 0 else { throw TransferError.invalidSource }
        let size = Int64(count)
        guard size <= maxSize else { throw TransferError.tooLarge }
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !name.hasPrefix("."),
              name.utf8.count <= 240,
              name.rangeOfCharacter(from: CharacterSet.controlCharacters.union(.init(charactersIn: "/\\:"))) == nil
        else { throw TransferError.invalidName }
        let node = try Node(device)
        let offer = UploadOffer(name: name, sha256: try Downloads.checksum(url), size: size)
        try Task.checkCancellation()
        var cursor: UploadCursor = try await node.post("uploads", offer)
        try cursor.check(size: size)
        await progress(cursor, size)
        if cursor.complete { return }
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        try input.seek(toOffset: UInt64(cursor.offset))
        while cursor.offset < size {
            try Task.checkCancellation()
            let length = Int(min(Int64(chunkSize), size - cursor.offset))
            guard let bytes = try input.read(upToCount: length), bytes.count == length else { throw NodeError.integrity }
            let next = try await node.sendPart(id: cursor.id, offset: cursor.offset, bytes: bytes)
            try next.check(size: size, previous: cursor, added: Int64(length))
            guard !next.complete else { throw NodeError.reply }
            cursor = next
            await progress(cursor, size)
        }
        try Task.checkCancellation()
        let done: UploadCursor = try await node.post("uploads/\(cursor.id)/finish", [String: String]())
        try done.check(size: size, previous: cursor)
        guard done.complete else { throw NodeError.reply }
        await progress(done, size)
    }
}
