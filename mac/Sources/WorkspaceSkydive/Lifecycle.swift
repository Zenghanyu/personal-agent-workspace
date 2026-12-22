import Foundation

enum DesktopIssue: String, Error, Codable {
    case unsupported, missing, accessibility, desktopLocked, alreadyOpen, hostClosed
    case launcherMissing, launchUncertain, inputUnavailable, sendUnavailable
    case listening, unconfirmed, unavailable, connectionLost, exitUnconfirmed
    case invalidRequest, cancelled, takeover, timeout
}

struct DesktopOrder: Decodable, Equatable {
    let nonce: String
    let prompt: String
    let seconds: Int

    func validate() throws {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard UUID(uuidString: nonce)?.uuidString.lowercased() == nonce,
              (15...90).contains(seconds), !trimmed.isEmpty,
              prompt.unicodeScalars.count <= 2000, !prompt.contains("\0")
        else { throw DesktopIssue.invalidRequest }
    }
}

struct DesktopEvent: Codable, Equatable {
    enum Phase: String, Codable { case opening, sent, working, closing, ended }
    let phase: Phase
    var issue: DesktopIssue?
    var closed: Bool?
    var sent: Bool?
    var forced: Bool?
}

enum AgentAction { case busy, idle, listening, missing }

struct CloseReport {
    let closed: Bool
    var forced = false
}

protocol DesktopDriver: AnyObject {
    /// This method must be read-only. A pre-existing instance never becomes ours.
    func check() throws
    func open() throws
    func fill(_ value: String) throws
    func send() throws
    func state() throws -> AgentAction
    func closeOwned() -> CloseReport
}

struct DesktopSession {
    let driver: DesktopDriver
    var now: () -> TimeInterval
    var wait: (TimeInterval) -> Void
    /// The read end of a private pipe, never a global keyboard or mouse hook.
    var interruption: () -> DesktopIssue?
    var event: (DesktopEvent) -> Void

    @discardableResult
    func run(_ order: DesktopOrder) -> DesktopEvent {
        let deadline = now() + Double(order.seconds)
        var attempted = false
        var sent = false
        var issue: DesktopIssue?
        func checkTime() throws {
            if let stop = interruption() { throw stop }
            if now() >= deadline { throw DesktopIssue.timeout }
        }
        do {
            try order.validate()
            try checkTime()
            try driver.check()
            try checkTime()
            attempted = true
            event(DesktopEvent(phase: .opening))
            try driver.open()
            try checkTime()
            try driver.fill(order.prompt)
            try checkTime()
            // No automatic retries after trying to submit. A lost reply may still mean it ran.
            sent = true
            try driver.send()
            event(DesktopEvent(phase: .sent))
            let started = now()
            var observedWork = false
            var idleSince: TimeInterval?
            while true {
                try checkTime()
                switch try driver.state() {
                case .listening: throw DesktopIssue.listening
                case .missing: throw DesktopIssue.unconfirmed
                case .busy:
                    if !observedWork { event(DesktopEvent(phase: .working)) }
                    observedWork = true
                    idleSince = nil
                case .idle:
                    if observedWork {
                        if idleSince == nil { idleSince = now() }
                    } else if now() - started >= 5 {
                        throw DesktopIssue.unconfirmed
                    }
                }
                if let idleSince, now() - idleSince >= 1 { break }
                wait(0.3)
            }
        } catch let failure as DesktopIssue { issue = failure }
        catch { issue = .unavailable }

        var closure: CloseReport?
        if attempted {
            event(DesktopEvent(phase: .closing))
            closure = driver.closeOwned()
            if closure?.closed != true { issue = .exitUnconfirmed }
        }
        let final = DesktopEvent(phase: .ended, issue: issue, closed: closure?.closed, sent: sent,
                                 forced: closure?.forced)
        event(final)
        return final
    }
}
