import CryptoKit
import Foundation

/// Display preferences never enter AgentSession, routing, or any network payload.
struct SessionMark: Codable, Equatable {
    var pinned = false
    var note = ""

    static func clean(_ input: String) -> String? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count <= 24, text.utf8.count <= 256,
              text.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else { return nil }
        return text
    }
}

struct SessionMarks: Codable, Equatable {
    static let key = "workspace.sessionMarks.v1"
    private var values: [String: [String: SessionMark]] = [:]
    var isEmpty: Bool { values.isEmpty }

    private static func digest(_ fields: String...) -> String {
        var hash = SHA256()
        for field in fields {
            hash.update(data: Data("\(field.utf8.count):".utf8))
            hash.update(data: Data(field.utf8))
        }
        return Data(hash.finalize()).base64EncodedString()
    }

    private static func owner(_ device: Device) -> String {
        digest(device.id, device.client, device.address.endpoint, device.address.pin)
    }

    private static func index(_ work: LocatedSession) -> String {
        digest(work.session.project) + "." + digest(work.session.tool, work.id)
    }

    subscript(work: LocatedSession) -> SessionMark {
        get {
            guard !values.isEmpty, work.device.grants.contains("sessions"),
                  let value = values[Self.owner(work.device)]?[Self.index(work)],
                  SessionMark.clean(value.note) == value.note else { return SessionMark() }
            return value
        }
        set {
            guard work.device.grants.contains("sessions"),
                  SessionMark.clean(newValue.note) == newValue.note else { return }
            let owner = Self.owner(work.device), index = Self.index(work)
            if newValue == SessionMark() {
                values[owner]?[index] = nil
                if values[owner]?.isEmpty == true { values[owner] = nil }
            } else {
                values[owner, default: [:]][index] = newValue
            }
        }
    }

    mutating func retain(_ devices: [Device]) {
        let owners = Set(devices.filter { $0.grants.contains("sessions") }.map(Self.owner))
        values = values.filter { owners.contains($0.key) }
    }

    mutating func restrict(_ device: Device, to projects: [String]) {
        guard !values.isEmpty else { return }
        let owner = Self.owner(device)
        guard let saved = values[owner] else { return }
        let allowed = Set(projects.map { Self.digest($0) })
        let keep = saved.filter { allowed.contains(String($0.key.prefix(while: { $0 != "." }))) }
        values[owner] = keep.isEmpty ? nil : keep
    }

    func rows(_ sessions: [LocatedSession], matching search: String) -> [LocatedSession] {
        var pinned = [LocatedSession](), other = [LocatedSession]()
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        for work in sessions {
            let mark = self[work]
            let names = work.device.searchNames + [work.session.tool, work.session.project,
                                                  String(work.id.prefix(6)), mark.note]
            guard query.isEmpty || names.joined(separator: " ").localizedCaseInsensitiveContains(query)
            else { continue }
            if mark.pinned { pinned.append(work) } else { other.append(work) }
        }
        return pinned + other
    }
}
