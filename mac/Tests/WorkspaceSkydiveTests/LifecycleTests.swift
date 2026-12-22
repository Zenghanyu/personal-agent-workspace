import XCTest
@testable import WorkspaceSkydive

private final class Simulated: DesktopDriver {
    var calls = [String]()
    var states: [AgentAction] = [.busy,.idle]
    var problem: String?
    var exit = CloseReport(closed: true)

    func check() throws {
        calls.append("check")
        if problem == "check" { throw DesktopIssue.alreadyOpen }
    }
    func open() throws {
        calls.append("open")
        if problem == "open" { throw DesktopIssue.launchUncertain }
    }
    func fill(_ value: String) throws {
        calls.append("fill")
        if problem == "fill" { throw DesktopIssue.inputUnavailable }
    }
    func send() throws {
        calls.append("send")
        if problem == "send" { throw DesktopIssue.sendUnavailable }
    }
    func state() throws -> AgentAction {
        if states.count > 1 { return states.removeFirst() }
        return states[0]
    }
    func closeOwned() -> CloseReport { calls.append("close"); return exit }
}

final class LifecycleTests: XCTestCase {
    private let task = DesktopOrder(nonce: UUID().uuidString.lowercased(), prompt: "sample text", seconds: 15)
    private func run(_ d: Simulated, stop: DesktopIssue? = nil, order: DesktopOrder? = nil) -> [DesktopEvent] {
        var now = 0.0
        var events: [DesktopEvent] = []
        let session = DesktopSession(driver:d, now:{ now }, wait:{ now += $0 },
                                     interruption:{ now >= 0.2 ? stop : nil }, event:{ events.append($0) })
        session.run(order ?? task)
        return events
    }

    func testNormalExitRequiresBusyThenStableIdle() {
        let driver = Simulated()
        driver.states = [.idle, .busy, .idle, .busy, .idle]
        let events = run(driver)
        XCTAssertEqual(events.map(\.phase), [.opening,.sent,.working,.closing,.ended])
        XCTAssertNil(events.last?.issue)
        XCTAssertEqual(events.last?.closed,true)
        XCTAssertEqual(driver.calls,["check","open","fill","send","close"])
    }

    func testDoNotTakeOverAnExistingInstanceOrStartMalformedRequest() {
        let driver = Simulated()
        driver.problem = "check"
        XCTAssertEqual(run(driver).last?.issue, .alreadyOpen)
        XCTAssertEqual(driver.calls,["check"])
        let rejected = DesktopOrder(nonce:task.nonce,prompt:" ",seconds:900)
        XCTAssertEqual(run(driver, order:rejected).last?.issue,.invalidRequest)
        XCTAssertEqual(driver.calls,["check"])
    }

    func testExitOnFailureOrUnexpectedUI() {
        for problem in ["open","fill","send"] {
            let driver = Simulated()
            driver.problem = problem
            let end = run(driver).last
            XCTAssertNotNil(end?.issue)
            XCTAssertEqual(end?.closed,true)
            XCTAssertEqual(driver.calls.last,"close")
            XCTAssertLessThanOrEqual(driver.calls.filter { $0=="send" }.count,1)
        }
        for (states, reason) in [([AgentAction.idle],DesktopIssue.unconfirmed),
                                 ([.missing],.unconfirmed),([.listening],.listening),([.busy],.timeout)] {
            let driver=Simulated()
            driver.states=states
            XCTAssertEqual(run(driver).last?.issue,reason)
            XCTAssertEqual(driver.calls.last,"close")
        }
    }

    func testCancelTakeoverAndLostConnection() {
        for reason in [DesktopIssue.cancelled,.takeover,.connectionLost] {
            let driver = Simulated()
            let end = run(driver,stop:reason).last
            XCTAssertEqual(end?.issue,reason)
            XCTAssertEqual(end?.closed,true)
        }
    }

    func testExitFailureIsNeverReportedAsSuccess() {
        let driver = Simulated()
        driver.exit = CloseReport(closed:false,forced:true)
        let end = run(driver).last
        XCTAssertEqual(end?.issue,.exitUnconfirmed)
        XCTAssertEqual(end?.closed,false)
        XCTAssertEqual(end?.forced,true)
    }

    func testDisconnectedOrStaleLeaseCannotBeRenewed() {
        var clock = 0.0
        let lease = Lease(clock:{clock})
        clock = 5
        lease.receive("watch")
        clock = 8
        XCTAssertNil(lease.issue())
        clock = 12
        lease.receive("watch")
        XCTAssertEqual(lease.issue(),.connectionLost)
        let fresh = Lease(clock:{clock})
        fresh.receive(nil)
        fresh.receive("watch")
        XCTAssertEqual(fresh.issue(),.connectionLost)
    }
}
