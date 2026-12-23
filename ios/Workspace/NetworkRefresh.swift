import Foundation
import Network

/// A phone-wide signal to retry known connections. It never identifies a VPN or trusts a route.
enum ConnectionPath: Equatable, Sendable {
    case unavailable
    case ready(interfaces: [Int], constrained: Bool, expensive: Bool)

    init(_ path: NWPath) {
        guard path.status == .satisfied else { self = .unavailable; return }
        self = .ready(interfaces: path.availableInterfaces.map(\.index).sorted(),
                      constrained: path.isConstrained, expensive: path.isExpensive)
    }
}

@MainActor
enum NetworkRefresh {
    static func watch(onChange: @escaping @MainActor () -> Void) async {
        let monitor = NWPathMonitor()
        let (updates, continuation) = AsyncStream<ConnectionPath>.makeStream()
        monitor.pathUpdateHandler = { continuation.yield(ConnectionPath($0)) }
        monitor.start(queue: DispatchQueue(label: "Workspace.path"))
        defer {
            monitor.cancel()
            continuation.finish()
        }
        await follow(updates, onChange: onChange)
    }

    static func follow(_ updates: AsyncStream<ConnectionPath>, settle: Duration = .milliseconds(750),
                       onChange: @escaping @MainActor () -> Void) async {
        var previous: ConnectionPath?
        var pending: Task<Void, Never>?
        defer { pending?.cancel() }
        for await path in updates {
            guard !Task.isCancelled else { return }
            guard previous != path else { continue }
            pending?.cancel()
            defer { previous = path }
            // Foreground entry already polls every pairing. Wait for a subsequent usable change.
            guard previous != nil, path != .unavailable else { continue }
            pending = Task {
                do { try await Task.sleep(for: settle) } catch { return }
                if !Task.isCancelled { onChange() }
            }
        }
    }
}

/// Each pairing keeps its own polling schedule. Interrupt only the timer, never the current read.
@MainActor
final class PollWake {
    private var sleeper: Task<Void, Error>?
    private var pending = false
    var waitingForRead = false

    func request() {
        pending = true
        sleeper?.cancel()
    }

    func wait(_ delay: Duration) async {
        if !pending && !Task.isCancelled {
            let timer = Task { try await Task.sleep(for: delay) }
            sleeper = timer
            await withTaskCancellationHandler {
                _ = try? await timer.value
            } onCancel: {
                timer.cancel()
            }
            sleeper = nil
        }
        pending = false
    }
}
