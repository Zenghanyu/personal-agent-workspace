import XCTest
@testable import Workspace

@MainActor
final class NetworkRefreshTests: XCTestCase {
    private let wifi = ConnectionPath.ready(interfaces: [1], constrained: false, expensive: false)
    private let backup = ConnectionPath.ready(interfaces: [2], constrained: false, expensive: true)

    func testInitialDuplicateAndInterruptedPathsDoNotStartExtraReads() async throws {
        let (updates, events) = AsyncStream<ConnectionPath>.makeStream()
        var count = 0
        let watch = Task {
            await NetworkRefresh.follow(updates, settle: .milliseconds(50)) { count += 1 }
        }
        defer { watch.cancel() }
        events.yield(wifi)
        events.yield(wifi)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(count, 0)
        events.yield(backup)
        events.yield(.unavailable)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(count, 0)
        events.yield(wifi)
        events.yield(backup)
        events.yield(backup)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(count, 1)
        events.yield(wifi)
        await Task.yield()
        watch.cancel()
        await watch.value
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(count, 1)
    }

    func testWakeDuringAReadIsRememberedOnceAndCancellationStopsTheTimer() async throws {
        let pulse = PollWake()
        pulse.request()
        pulse.request()
        let clock = ContinuousClock()
        let start = clock.now
        await pulse.wait(.seconds(2))
        XCTAssertLessThan(start.duration(to: clock.now), .seconds(1))
        var finished = false
        let task = Task {
            await pulse.wait(.seconds(2))
            finished = true
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(finished)
        task.cancel()
        await task.value
        XCTAssertTrue(finished)
        XCTAssertLessThan(start.duration(to: clock.now), .seconds(1))
    }

    func testCancelRealSystemObserver() async throws {
        let watch = Task { await NetworkRefresh.watch {} }
        try await Task.sleep(for: .milliseconds(150))
        watch.cancel()
        await watch.value
    }

    #if targetEnvironment(simulator)
    func testRecoverSessionsBeforeSlowPeerCompletes() async throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Workspace Reconnect QA" else {
            throw XCTSkip("Only for the isolated two-node path fixture")
        }
        let domain = "Workspace.Reconnect." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let fleet = Fleet(defaults: defaults)
        guard fleet.devices.isEmpty else { throw NodeError.duplicate }
        for label in ["Slow", "Fast"] {
            let invite = try disposableInvite("Route\(label).json")
            guard invite.name == "Route \(label)", invite.grants == ["sessions"],
                  try invite.address.checkedURL().host == "127.0.0.1" else { throw NodeError.invite }
            try await fleet.pair(invite)
        }
        let fast = try XCTUnwrap(fleet.devices.first { $0.role == "secondary" })
        XCTAssertEqual(fleet.online.count, 2)
        let (updates, events) = AsyncStream<ConnectionPath>.makeStream()
        let watch = Task { await NetworkRefresh.follow(updates) { fleet.pathRecovered() } }
        let reads = fleet.devices.map { device in Task { await fleet.observe(client: device.client) } }
        defer { watch.cancel(); reads.forEach { $0.cancel() } }
        events.yield(wifi)
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(6)
        while fleet.errors[fast.id] == nil && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertNil(fleet.online[fast.id])
        let start = clock.now
        events.yield(.unavailable)
        events.yield(wifi)
        events.yield(backup)
        events.yield(backup)
        while fleet.online[fast.id] == nil && clock.now < start + .seconds(6) {
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(fleet.online[fast.id]?.id, fast.id)
        XCTAssertNil(fleet.errors[fast.id])
        try await Task.sleep(for: .seconds(1.5))
        XCTAssertNotNil(fleet.catalogs[fast.id])
        XCTAssertEqual(fleet.online.count, 2)
        watch.cancel()
        await watch.value
        for device in fleet.devices { try await fleet.unpair(device) }
        for read in reads { await read.value }
        XCTAssertTrue(fleet.devices.isEmpty)
    }
    #endif
}
