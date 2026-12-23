import CryptoKit
import Foundation

struct UploadDraft: Identifiable, Sendable {
    enum Source: Sendable {
        case file(URL)
        case answer(Data)
    }

    let id = UUID()
    let source: Source
    let name: String
    let device: Device
    var resuming: UploadCursor?

    init(url: URL, device: Device, resuming: UploadCursor? = nil) {
        source = .file(url)
        name = resuming?.offer?.name ?? url.lastPathComponent
        self.device = device
        self.resuming = resuming
    }

    init(answer: Data, name: String, device: Device) {
        source = .answer(answer)
        self.name = name
        self.device = device
    }
}

struct UploadOffer: Encodable, Sendable, Equatable {
    let name, sha256: String
    let size: Int64
}

struct UploadCursor: Decodable, Sendable, Equatable {
    let id: String
    let offset: Int64
    let complete: Bool
    var revision: String? = nil
    // Only bind a retry to the original local offer or a validated pending record.
    var offer: UploadOffer? = nil
    private enum CodingKeys: CodingKey { case id, offset, complete, revision }

    var path: String { "uploads/" + id + (revision.map { "/" + $0 } ?? "") }

    func check(size: Int64, previous: UploadCursor? = nil, added: Int64 = 0) throws {
        guard id.utf8.count == 64,
              id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              offset >= 0 && offset <= size,
              !complete || offset == size
        else { throw NodeError.reply }
        if let revision {
            guard revision.utf8.count == 32,
                  revision.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
            else { throw NodeError.reply }
        }
        if let previous {
            guard previous.id == id, added >= 0, offset - added == previous.offset,
                  complete || previous.revision == nil || (revision != nil && revision != previous.revision)
            else { throw NodeError.reply }
        }
    }
}

struct PendingUpload: Decodable, Sendable, Equatable, Identifiable {
    let id, revision, name, sha256: String
    let size: Int64
    let offset: Int64?
    let expires: TimeInterval

    var path: String { "uploads/" + id + "/" + revision }
    var cursor: UploadCursor? {
        guard let offset else { return nil }
        return UploadCursor(id: id, offset: offset, complete: false, revision: revision,
                            offer: UploadOffer(name: name, sha256: sha256, size: size))
    }

    func validate() throws {
        try Delivery(id: id, name: name, sha256: sha256, size: size, modified: 0).validate()
        guard size <= Uploads.maxSize, expires.isFinite, expires > 0 else { throw NodeError.reply }
        // An unreadable part has no offset, but its delete path still needs validation.
        try UploadCursor(id: id, offset: offset ?? 0, complete: false, revision: revision).check(size: size)
    }
}

extension Node {
    func pendingUploads() async throws -> [PendingUpload] {
        let rows: [PendingUpload] = try await get("uploads")
        guard rows.count <= 8, Set(rows.map(\.id)).count == rows.count else { throw NodeError.reply }
        try rows.forEach { try $0.validate() }
        return rows
    }

    func sendPart(cursor: UploadCursor, bytes: Data) async throws -> UploadCursor {
        var req = request(cursor.path + "/parts", method: "POST",
                          query: [URLQueryItem(name: "offset", value: String(cursor.offset))])
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.httpBody = bytes
        return try JSONDecoder().decode(UploadCursor.self, from: await execute(req))
    }

    func finishUpload(_ cursor: UploadCursor) async throws -> UploadCursor {
        guard !cursor.complete, let offer = cursor.offer, cursor.offset == offer.size else { throw NodeError.reply }
        try cursor.check(size: offer.size)
        let done: UploadCursor = try await post(cursor.path + "/finish", [String: String]())
        try done.check(size: offer.size, previous: cursor)
        guard done.complete else { throw NodeError.reply }
        return done
    }
}

enum Uploads {
    static let maxSize: Int64 = 1_073_741_824
    static let chunkSize = 262_144

    static func send(_ url: URL, name: String, device: Device,
                     progress: @Sendable (UploadCursor, Int64) async -> Void) async throws {
        try await send(.file(url), name: name, device: device, progress: progress)
    }

    static func send(_ source: UploadDraft.Source, name: String, device: Device,
                     resuming: UploadCursor? = nil,
                     progress: @Sendable (UploadCursor, Int64) async -> Void) async throws {
        guard device.grants.contains("files"), device.grants.contains("upload") else { throw NodeError.forbidden }
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !name.hasPrefix("."),
              name.utf8.count <= 240,
              name.rangeOfCharacter(from: CharacterSet.controlCharacters.union(.init(charactersIn: "/\\:"))) == nil
        else { throw TransferError.invalidName }
        switch source {
        case .file(let url):
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard url.isFileURL, info.isRegularFile == true, info.isSymbolicLink != true,
                  let count = info.fileSize, count >= 0 else { throw TransferError.invalidSource }
            guard Int64(count) <= maxSize else { throw TransferError.tooLarge }
            let offer = UploadOffer(name: name, sha256: try Downloads.checksum(url), size: Int64(count))
            let input = try FileHandle(forReadingFrom: url)
            defer { try? input.close() }
            try await transfer(offer, device: device, resuming: resuming, progress: progress) { offset, length in
                try input.seek(toOffset: UInt64(offset))
                return try input.read(upToCount: length)
            }
        case .answer(let bytes):
            // Keep replies in memory. A cancelled transfer leaves no plaintext file on the phone.
            guard Int64(bytes.count) <= maxSize else { throw TransferError.tooLarge }
            let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            let offer = UploadOffer(name: name, sha256: hash, size: Int64(bytes.count))
            try await transfer(offer, device: device, resuming: resuming, progress: progress) { offset, length in
                let start = bytes.startIndex + Int(offset)
                return bytes.subdata(in: start..<(start + length))
            }
        }
    }

    private static func transfer(_ offer: UploadOffer, device: Device, resuming: UploadCursor?,
                                 progress: @Sendable (UploadCursor, Int64) async -> Void,
                                 read: (Int64, Int) throws -> Data?) async throws {
        let size = offer.size
        if let resuming, resuming.offer != offer { throw TransferError.sourceChanged }
        let node = try Node(device)
        try Task.checkCancellation()
        var cursor: UploadCursor
        if let resuming, resuming.revision != nil {
            try resuming.check(size: size)
            let rows = try await node.pendingUploads()
            guard let row = rows.first(where: { $0.id == resuming.id }) else {
                throw NodeError.response(404, "upload_missing")
            }
            guard row.cursor == resuming else { throw NodeError.response(409, "upload_changed") }
            cursor = resuming
        } else {
            cursor = try await node.post("uploads", offer)
        }
        try cursor.check(size: size)
        cursor.offer = offer
        await progress(cursor, size)
        if cursor.complete { return }
        while cursor.offset < size {
            try Task.checkCancellation()
            let length = Int(min(Int64(chunkSize), size - cursor.offset))
            guard let bytes = try read(cursor.offset, length), bytes.count == length else { throw NodeError.integrity }
            var next = try await node.sendPart(cursor: cursor, bytes: bytes)
            try next.check(size: size, previous: cursor, added: Int64(length))
            guard !next.complete else { throw NodeError.reply }
            next.offer = offer
            cursor = next
            await progress(cursor, size)
        }
        try Task.checkCancellation()
        let done = try await node.finishUpload(cursor)
        await progress(done, size)
    }
}
