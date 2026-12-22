import CryptoKit
import Foundation

enum AutomaticRule: String, Codable, CaseIterable, Sendable {
    case inherit, ask, automatic

    var title: String {
        switch self {
        case .inherit: "跟随默认"
        case .ask: "先确认"
        case .automatic: "自动执行"
        }
    }
}

/// Local custom-mode preferences. They can select a stricter submission, never add a device grant.
struct ExecutionRules: Codable, Equatable, Sendable {
    private var rules = [String: [String: AutomaticRule]]()

    private static func key(_ action: String, project: String?) -> String {
        guard let project, action == "resume" else { return action }
        let digest = SHA256.hash(data: Data(project.utf8))
        return action + "." + Data(digest).base64EncodedString()
    }

    func rule(client: String, action: String, project: String? = nil) -> AutomaticRule {
        rules[client]?[Self.key(action, project: project)] ?? .inherit
    }

    mutating func set(_ value: AutomaticRule, client: String, action: String, project: String? = nil) {
        guard ["chat","resume"].contains(action), project == nil || action == "resume" else { return }
        let id = Self.key(action, project: project)
        if value == .inherit {
            rules[client]?[id] = nil
            if rules[client]?.isEmpty == true { rules[client] = nil }
        } else { rules[client, default: [:]][id] = value }
    }

    mutating func forget(_ client: String) { rules[client] = nil }
    mutating func revoked(_ removed: Set<String>, client: String) {
        guard var saved = rules[client] else { return }
        for key in saved.keys where saved[key] == .automatic {
            if (key == "chat" && removed.contains("chat")) ||
               (key.hasPrefix("resume") && !removed.isDisjoint(with: ["sessions","resume"])) {
                saved[key] = .ask
            }
        }
        rules[client] = saved
    }
    func hasRules(_ client: String) -> Bool { rules[client]?.isEmpty == false }

    func automatic(_ device: Device, action: String, project: String? = nil, fallback: Bool) -> Bool {
        guard ["chat","resume"].contains(action), device.grants.contains(action) else { return false }
        if action == "resume" {
            guard device.grants.contains("sessions"), let project, !project.isEmpty else { return false }
            let specific = rule(client: device.client, action: action, project: project)
            if specific != .inherit { return specific == .automatic }
        }
        let general = rule(client: device.client, action: action)
        return general == .inherit ? fallback : general == .automatic
    }
}

struct ApprovalPlan: Equatable, Sendable {
    let mode: Autonomy
    let automatic: [String]
    var asks: Bool { mode == .assisted || (mode == .custom && automatic.isEmpty) }

    init(mode: Autonomy, requestConfirmation: Bool, action: String, allowed: Bool) {
        self.mode = requestConfirmation ? .assisted : mode
        automatic = self.mode == .custom && allowed ? [action] : []
    }
}

extension Submission {
    var wouldStart: Bool {
        mode == .autonomous || (mode == .custom && automatic.contains(ref == nil ? "chat" : "resume"))
    }

    func restrictedForRetry(_ plan: ApprovalPlan, stillCollecting: Bool) -> Self {
        let confirm = wouldStart && plan.asks
        return Submission(id: id, thread: thread, prompt: prompt, ref: ref, mode: confirm ? .assisted : mode,
                          automatic: confirm ? [] : automatic, project: project, collect: collect && stillCollecting,
                          omitMemory: omitMemory, sessionUpdated: sessionUpdated)
    }
}

extension Fleet {
    func approval(for device: Device, action: String, project: String? = nil,
                  mode: Autonomy, askOnce: Bool = false, fallback: Bool) -> ApprovalPlan {
        let allowed = executionRules.automatic(device, action: action, project: project, fallback: fallback)
        return ApprovalPlan(mode: mode, requestConfirmation: askOnce, action: action, allowed: allowed)
    }
}
