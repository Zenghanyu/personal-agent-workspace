import Foundation

struct ObservedProcess: Decodable, Identifiable, Sendable {
    let pid: Int
    let name, state: String
    let memory: Int64
    let cpu: Double
    var id: Int { pid }
}

struct ObservedService: Decodable, Identifiable, Hashable, Sendable {
    let id, label, kind, state: String
    var log: Bool { kind == "log" }
    var container: Bool { kind == "container" }
    var problem: Bool { ["failed", "dead", "restarting"].contains(state) }
    var stopped: Bool { ["stopped", "exited", "paused"].contains(state) }
    var description: String {
        switch state {
        case "running": "运行中"
        case "failed": "失败"
        case "dead": "已失效"
        case "exited": "已退出"
        case "restarting": "重启中"
        case "paused": "已暂停"
        case "stopped": "已停止"
        case "starting": "启动中"
        case "stopping": "停止中"
        case "created": "已创建"
        case "removing": "移除中"
        default: "未获取状态"
        }
    }
}

struct MonitorReport: Decodable, Sendable {
    let timestamp: Double
    let total, cores: Int
    let processes: [ObservedProcess]
    let sources: [ObservedService]

    func validate() throws {
        guard total >= processes.count, processes.count <= 40, cores > 0, cores < 1_000_000,
              Set(processes.map(\.id)).count == processes.count,
              processes.allSatisfy({ $0.pid >= 0 && $0.memory >= 0 && $0.cpu >= 0 && $0.cpu.isFinite &&
                  $0.name.count <= 80 && $0.name.rangeOfCharacter(from: .controlCharacters) == nil }),
              sources.count <= 24, Set(sources.map(\.id)).count == sources.count,
              sources.allSatisfy({ BarkLink.isHex($0.id, length: 24) && $0.label.count <= 52 &&
                  $0.label.rangeOfCharacter(from: .controlCharacters) == nil &&
                  ["service", "user-service", "log", "container"].contains($0.kind) })
        else { throw NodeError.reply }
    }

    var services: [ObservedService] { sources.filter { !$0.log } }

    /// Only fixed text and rounded numbers. No OS values or log strings are interpolated.
    func summary(_ status: DeviceStatus) -> String {
        func percent(_ value: Double) -> String { "\(Int(min(max(value, 0), 100).rounded()))%" }
        let unknown = services.filter { $0.description == "未获取状态" }.count
        let failed = services.filter(\.problem).count
        let stopped = services.filter(\.stopped).count
        return """
        请根据这次采样帮我判断设备状态，说明可能的问题与排查顺序。只提供建议，不运行命令，不调用工具。
        CPU \(percent(status.cpu))（\(cores) 核），内存 \(percent(status.memory))，磁盘 \(percent(status.disk))。
        当前账号有 \(total) 个进程。监测的服务和容器共 \(services.count) 个，其中异常 \(failed) 个，暂停或停止 \(stopped) 个，状态未知 \(unknown) 个。
        """
    }
}

struct MonitorLines: Decodable {
    let lines: [String]
    let truncated: Bool
}

extension Fleet {
    func monitorStatus(_ device: Device) -> DeviceStatus? {
        guard devices.contains(where: { $0.client == device.client && $0.id == device.id && $0.grants.contains("monitor") }),
              let status = online[device.id], status.grants.contains("monitor") else { return nil }
        return status
    }
}

extension Node {
    func diagnostics() async throws -> MonitorReport {
        let report: MonitorReport = try await get("monitor")
        try report.validate()
        return report
    }

    func logTail(_ entry: ObservedService) async throws -> MonitorLines {
        guard entry.log, BarkLink.isHex(entry.id, length: 24) else { throw NodeError.reply }
        let tail: MonitorLines = try await get("monitor/logs/" + entry.id)
        guard tail.lines.count <= 80, tail.lines.allSatisfy({ $0.count <= 320 }) else { throw NodeError.reply }
        return tail
    }
}
