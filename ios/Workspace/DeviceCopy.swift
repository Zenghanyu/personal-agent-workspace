import CryptoKit
import Foundation

struct CachedOrigin: Codable, Hashable, Sendable {
    let source, original: String
    let expires: Double

    var until: String {
        let date = Date(timeIntervalSince1970: expires)
        return date > Date() ? "暂存至 " + date.formatted(date: .abbreviated, time: .shortened) : "暂存已到期"
    }

    func matches(_ file: Delivery, from owner: Device, copy: Delivery, now: Double) -> Bool {
        source == owner.id && original == file.id && expires > now &&
        file.sha256 == copy.sha256 && file.size == copy.size && file.name == copy.name &&
        file.cache == nil && copy.cache == self
    }
}

extension Device {
    var cacheMarker: String {
        SHA256.hash(data: Data((id + "." + address.pin).utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

struct Replica: Identifiable, Sendable {
    let device: Device
    let file: Delivery
    var id: String { device.client + file.id }
}

struct CacheRecord: Identifiable, Decodable, Equatable, Sendable {
    let id, source, original, name, sha256: String
    let size, offset: Int64
    let days: Int
    let expires: Double
    let complete: Bool
    let ticket: String?

    func validate() throws {
        let meta = Delivery(id: id, name: name, sha256: sha256, size: size, modified: 0,
                            cache: CachedOrigin(source: source, original: original, expires: expires))
        try meta.validate()
        guard [1,7].contains(days), size <= Uploads.maxSize, (0...size).contains(offset),
              !complete || (offset == size && ticket == nil),
              ticket.map({ BarkLink.isHex($0, length: 64) }) ?? true else { throw NodeError.reply }
    }

    func matches(_ file: Delivery, from device: Device) -> Bool {
        file.cache == nil && original == file.id && source == device.id &&
        name == file.name && sha256 == file.sha256 && file.size == size
    }

    var progress: String {
        ByteCountFormatter.string(fromByteCount: offset, countStyle: .file) + " / " +
        ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }
}

struct SendingState: Decodable, Sendable {
    let state: String
    let issue: String?
    var expires: Double? = nil
    var retryAt: Double? = nil

    var active: Bool { state == "sending" || state == "waiting" }

    func checked() throws -> SendingState {
        guard ["sending", "waiting", "failed", "complete"].contains(state),
              expires.map({ (0...253_402_300_799).contains($0) }) ?? true,
              retryAt.map({ (0...253_402_300_799).contains($0) }) ?? true,
              state != "waiting" || (expires != nil && retryAt != nil) else { throw NodeError.reply }
        return self
    }
}

enum CopyIssue {
    static func explain(_ code: String?) -> String {
        switch code {
        case "invalid_receiver", "copy_mismatch": "目标身份或文件信息不匹配，已停止发送。"
        case "receiver_offline": "源设备暂时无法连接目标设备，可以稍后续传。"
        case "deposit_missing": "本次传输凭证已失效，请重新发起暂存。"
        case "permission_denied": "文件权限或设备间信任已撤销。"
        case "file_changed", "copy_changed": "原文件或暂存文件已变化，请重新选择。"
        case "transfer_limit": "源设备当前传输较多，请稍后再试。"
        case "cache_limit": "目标设备的暂存空间或并发名额不足，请先管理暂存。"
        case "copy_busy": "暂存正在进行，请稍后刷新进度。"
        case "recovery_unavailable": "原设备暂时无法保存续传信息。请检查电脑端，或关闭自动续传后重试。"
        case "storage_full": "目标设备空间不足。"
        case "upload_corrupt": "校验失败，请取消暂存并重新发送。"
        default: "传输已中断。核对两端设备状态后再试。"
        }
    }

    static func explain(_ error: Error) -> String {
        if case NodeError.response(_, let issue) = error { return explain(issue) }
        return TransferError.explain(error)
    }
}

extension Node {
    func copies() async throws -> [CacheRecord] {
        let list: [CacheRecord] = try await get("cache")
        guard list.count <= 128, Set(list.map(\.id)).count == list.count else { throw NodeError.reply }
        for record in list {
            try record.validate()
            guard record.ticket == nil else { throw NodeError.reply }
        }
        return list
    }

    func transfer(_ id: String) async throws -> SendingState {
        guard BarkLink.isHex(id, length: 64) else { throw NodeError.reply }
        let state: SendingState = try await get("transfers/" + id)
        return try state.checked()
    }

    func removeCopy(_ id: String) async throws {
        guard BarkLink.isHex(id, length: 64) else { throw NodeError.reply }
        try await delete("cache/" + id)
    }

    static func copy(_ file: Delivery, from source: Device, to destination: Device,
                     days: Int, autoResume: Bool = false) async throws {
        struct Reservation: Encodable {
            let source, original, name, sha256: String
            let size: Int64
            let days: Int
        }
        struct Send: Encodable {
            let target, original, copy, ticket: String
            let autoResume: Bool?
        }
        struct Accepted: Decodable { let accepted: Bool }
        try file.validate()
        guard source.id != destination.id, file.cache == nil, source.grants.contains("files"),
              ["host", "secondary"].contains(destination.role),
              Set(["files","upload"]).isSubset(of: destination.grants),
              file.job == nil || source.hasTaskFileGrants, [1,7].contains(days) else { throw NodeError.forbidden }
        guard file.size <= Uploads.maxSize else { throw TransferError.tooLarge }
        let offer = Reservation(source: source.id, original: file.id, name: file.name,
                                sha256: file.sha256, size: file.size, days: days)
        let origin = try Node(source)
        let target = try Node(destination)
        let config = try await origin.status()
        guard !autoResume || config.transferRecovery == true else {
            throw NodeError.response(409, "recovery_unavailable")
        }
        guard config.id == source.id, config.cacheTargets?.contains(destination.cacheMarker) == true,
              config.grants.contains("files"), file.job == nil || config.hasTaskFileGrants else {
            throw NodeError.forbidden
        }
        let status = try await target.status()
        guard status.id == destination.id, status.cacheReceiver == true else { throw NodeError.identity }
        // Reserving a second time invalidates the credential of an existing transfer.
        if config.transferRecovery == true, let existing = try await target.copies().first(where: {
            !$0.complete && $0.matches(file, from: source)
        }) {
            do {
                if try await origin.transfer(existing.id).active { throw NodeError.response(409, "copy_busy") }
            } catch NodeError.response(404, _) {
                // No queued request on the source. It is safe to request a fresh ticket.
            }
        }
        let reservation: CacheRecord = try await target.post("cache", offer)
        try reservation.validate()
        guard reservation.matches(file, from: source) else { throw NodeError.reply }
        if reservation.complete { return }
        guard let ticket = reservation.ticket, reservation.days == days else { throw NodeError.reply }
        // The phone never persists the ticket. Only an explicitly opted-in source may seal it.
        let receipt: Accepted = try await origin.post("transfers", Send(target: destination.cacheMarker,
                    original: file.id, copy: reservation.id, ticket: ticket,
                    autoResume: autoResume ? true : nil))
        guard receipt.accepted else { throw NodeError.reply }
    }
}

extension Fleet {
    func cacheTargets(from source: Device) -> [Device] {
        guard canReadFiles(source), let status = online[source.id],
              let peers = status.cacheTargets, peers.count <= 32 else { return [] }
        return devices.filter { candidate in
            candidate.id != source.id && canReadFiles(candidate) && candidate.grants.contains("upload") &&
            ["host", "secondary"].contains(candidate.role) && online[candidate.id]?.cacheReceiver == true &&
            peers.contains(candidate.cacheMarker)
        }
    }

    func replicas(_ file: Delivery, from source: Device) -> [Replica] {
        guard file.cache == nil, canReadFiles(source) else { return [] }
        let now = Date().timeIntervalSince1970
        return devices.compactMap { candidate in
            guard candidate.id != source.id, canReadFiles(candidate),
                  let copy = deliveries[candidate.client]?.files.first(where: {
                    $0.cache?.matches(file, from: source, copy: $0, now: now) == true
                  }) else { return nil }
            return Replica(device: candidate, file: copy)
        }
    }
}
