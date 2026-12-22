import AppKit
import Darwin
import Foundation

/// A disconnected service closes stdin. The worker independently expires stale heartbeats.
final class Lease {
    private let lock = NSLock()
    private var last: Double
    private var stopped: DesktopIssue?
    private let clock: () -> Double

    init(clock: @escaping () -> Double) {
        self.clock = clock
        last = clock()
    }

    func receive(_ line: String?) {
        lock.lock()
        defer { lock.unlock() }
        guard stopped == nil else { return }
        if clock() - last > 6 { stopped = .connectionLost; return }
        switch line {
        case "watch": last = clock()
        case "takeover": stopped = .takeover
        case "cancel": stopped = .cancelled
        default: stopped = .connectionLost
        }
    }

    func issue() -> DesktopIssue? {
        lock.lock()
        defer { lock.unlock() }
        if stopped == nil && clock() - last > 6 { stopped = .connectionLost }
        return stopped
    }
}

@main
enum Bridge {
    private static func emit<T: Encodable>(_ value: T) {
        guard var data = try? JSONEncoder().encode(value) else { return }
        data.append(0x0a)
        try? FileHandle.standardOutput.write(contentsOf: data)
    }

    static func main() {
        signal(SIGPIPE, SIG_IGN)
        let driver = MacDriver()
        if CommandLine.arguments.dropFirst().elementsEqual(["probe"]) {
            do {
                try driver.check()
                emit(["status":"ready"])
            } catch let problem as DesktopIssue { emit(["status":problem.rawValue]) }
            catch { emit(["status":DesktopIssue.unavailable.rawValue]) }
            return
        }
        guard CommandLine.arguments.dropFirst().elementsEqual(["run"]),
              let input = readLine(), input.utf8.count <= 16384,
              let order = try? JSONDecoder().decode(DesktopOrder.self, from: Data(input.utf8))
        else {
            emit(DesktopEvent(phase: .ended, issue: .invalidRequest, sent: false))
            return
        }

        // mach_continuous_time includes system sleep, unlike systemUptime.
        let started = ContinuousClock.now
        let clock = { () -> Double in
            let duration = started.duration(to: .now).components
            return Double(duration.seconds) + Double(duration.attoseconds) / 1e18
        }
        let lease = Lease(clock: clock)
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        let stops = [SIGTERM, SIGINT].map { code -> DispatchSourceSignal in
            let source = DispatchSource.makeSignalSource(signal: code, queue: .global())
            source.setEventHandler { lease.receive("cancel") }
            source.resume()
            return source
        }
        DispatchQueue.global(qos: .userInitiated).async {
            while let message = readLine() {
                lease.receive(message)
                if message != "watch" { return }
            }
            lease.receive(nil)
        }
        driver.beforeAction = {
            if let issue = lease.issue() { throw issue }
            if clock() >= Double(order.seconds) { throw DesktopIssue.timeout }
        }
        withExtendedLifetime(stops) {
            let session = DesktopSession(driver: driver, now: clock, wait: pump, interruption: lease.issue,
                                         event: { emit($0) })
            _ = session.run(order)
        }
    }
}
