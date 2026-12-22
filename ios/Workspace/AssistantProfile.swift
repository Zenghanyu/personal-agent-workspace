import Foundation

struct ProfileEdits: Codable, Equatable, Sendable {
    let version: String
    var model: String
    var enabled: Bool
    var notes: String

    var valid: Bool {
        notes.unicodeScalars.count <= 1800 &&
        (!enabled || !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
}

struct AssistantProfile: Decodable, Equatable, Sendable {
    let version, model, defaultModel: String
    let enabled: Bool
    let notes: String
    let choices: [String]

    var edits: ProfileEdits { ProfileEdits(version: version, model: model, enabled: enabled, notes: notes) }
    static let models = ["deepseek/deepseek-flash": "DeepSeek Flash", "deepseek/deepseek-v4-pro": "DeepSeek V4 Pro"]
    static func name(_ key: String) -> String {
        if key == "default" { return "跟随主机" }
        if key == "unknown" { return "较早的对话" }
        return models[key] ?? "主机默认模型"
    }

    func validate() throws {
        guard BarkLink.isHex(version, length: 32), edits.valid,
              choices.count <= 3, choices.first == "default", Set(choices).count == choices.count,
              choices.allSatisfy({ $0 == "default" || Self.models[$0] != nil }),
              model == "default" || Self.models[model] != nil else { throw NodeError.reply }
    }
}

struct ModelUsage: Decodable, Identifiable {
    let model: String
    let completed, reported, tokens, inputs, outputs, cached, cacheReports, priced: Int
    let low, high: Int64
    let seconds: Double
    var id: String { model }

    var estimate: String {
        guard priced > 0 else { return "暂无费用明细" }
        func money(_ value: Int64) -> String {
            if value > 0 && value < 1000 { return "< $0.000001" }
            return "$" + (Double(value) / 1_000_000_000).formatted(.number.precision(.fractionLength(2...6)))
        }
        return low == high ? money(low) : money(low) + " – " + money(high)
    }
}

struct UsageReport: Decodable {
    let days: Int
    let currency, priceVersion: String
    let models: [ModelUsage]

    func validate(days expected: Int) throws {
        guard days == expected, currency == "USD", models.count <= 8,
              Set(models.map(\.id)).count == models.count else { throw NodeError.reply }
        for row in models {
            guard row.low >= 0, row.high >= row.low, row.seconds.isFinite, row.seconds >= 0,
                  [row.completed,row.reported,row.tokens,row.inputs,row.outputs,row.cached,row.cacheReports,row.priced]
                    .allSatisfy({ $0 >= 0 && $0 <= Int.max / 10 }),
                  row.reported <= row.completed, row.priced <= row.reported,
                  row.cacheReports <= row.reported, row.cached <= row.inputs else { throw NodeError.reply }
        }
    }
}

extension Node {
    func assistantProfile() async throws -> AssistantProfile {
        let item: AssistantProfile = try await get("assistant")
        try item.validate()
        return item
    }
    func saveProfile(_ value: ProfileEdits) async throws -> AssistantProfile {
        guard value.valid else { throw NodeError.reply }
        let item: AssistantProfile = try await post("assistant", value)
        try item.validate()
        return item
    }
    func usage(days: Int) async throws -> UsageReport {
        let report: UsageReport = try await get("assistant/usage",query:[URLQueryItem(name:"days",value:String(days))])
        try report.validate(days: days)
        return report
    }
}

extension Fleet {
    func supportsAssistantSettings(_ host: Device) -> Bool {
        self.host?.client == host.client && online[host.id]?.assistantSettings == true &&
            online[host.id]?.grants.contains("chat") == true
    }
}
