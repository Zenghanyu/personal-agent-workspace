#if !targetEnvironment(simulator)
import Foundation
import QuickLook
import XCTest
@testable import Workspace

/// A single-use, explicitly staged physical-device acceptance run.
/// No new pairing, outgoing commands, user documents or captured frames leave the app.
@MainActor
final class FieldTests: XCTestCase {
    struct Ticket: Decodable {
        let nonce: UUID
        let issued: Double
    }

    private func ticket(_ name: String) throws -> String {
        let path = URL.cachesDirectory.appending(path: "WorkspaceField\(name).json")
        if !FileManager.default.fileExists(atPath: path.path) {
            throw XCTSkip("Physical check requires a one-use ticket in the test app container")
        }
        let data = try Data(contentsOf: path)
        try FileManager.default.removeItem(at: path)
        let value = try JSONDecoder().decode(Ticket.self, from: data)
        guard abs(value.issued - Date().timeIntervalSince1970) < 300 else { throw NodeError.expired }
        return value.nonce.uuidString.lowercased()
    }

    private func existing(_ role: String, _ required: Set<String>) async throws -> Device {
        let devices = Fleet().devices.filter { $0.role == role }
        guard devices.count == 1, var device = devices.first,
              try device.address.checkedURL().host?.hasPrefix("100.") == true else { throw NodeError.identity }
        let status = try await Node(device).status()
        guard status.id == device.id, status.role == role, required.isSubset(of: status.grants) else {
            throw NodeError.forbidden
        }
        device.grants = status.grants
        return device
    }

    func testStoredPairingKeys() throws {
        _ = try ticket("Keys")
        let devices = Fleet().devices
        guard devices.map(\.role).sorted() == ["host", "primary"] else { throw NodeError.identity }
        for device in devices {
            let key = try device.credential.read()
            XCTAssertFalse(key.isEmpty)
        }
    }

    private func verifiedHost() async throws -> (Device, Node) {
        let host = try await existing("host", ["chat"])
        let board = try Node(host)
        let status = try await board.status()
        XCTAssertTrue(status.planHost == true && status.assistantSettings == true)
        XCTAssertTrue(status.planTargets?.contains(host.cacheMarker) == true)
        let profile = try await board.assistantProfile()
        try profile.validate()
        let usage = try await board.usage(days: 7)
        try usage.validate(days: 7)
        print("Host Bark active: \(status.bark?.active == true), paused: \(status.bark?.paused == true)")
        return (host, board)
    }

    /// Only reads from the paired host. The user's main computer can be offline.
    func testPairedHostReadiness() async throws {
        _ = try ticket("HostStatus")
        _ = try await verifiedHost()
    }

    /// Validate the original pairings and a synthetic routing preview only.
    /// Never start a plan, inspect real session contents, invoke a model or change user settings.
    func testPairedPlanReadiness() async throws {
        _ = try ticket("Plan")
        let primary = try await existing("primary", ["sessions", "resume"])
        let (host, board) = try await verifiedHost()
        let executor = try await Node(primary).status()
        XCTAssertTrue(executor.planTargets?.contains(host.cacheMarker) == true)
        let testDevice = Device(id: "test", name: "Preview", role: "primary", platform: "Darwin",
                                client: "preview", address: primary.address, grants: ["sessions","resume"])
        let example = AgentSession(ref: String(repeating: "d", count: 32), tool: "OMP", project: "Sample",
                                   state: "idle", updated: 1, resumable: true)
        let options = [PlanTarget(device: testDevice, session: example, offersFiles: false),
                       PlanTarget(device: host, session: nil, offersFiles: false)]
        let request = PlanPreview(prompt: "OMP review then OpenClaw outline", targets: options)
        let reply: PlanSuggestion = try await board.post("plans/preview", request)
        let steps = try reply.draft(among: options)
        try PlanDraftStep.validate(steps, among: options)
        XCTAssertEqual(steps.count, 2)
        XCTAssertEqual(steps.map(\.target), options.map { Optional($0.id) })
        XCTAssertEqual(steps.last?.after.first, steps.first?.id)
        _ = try await board.plans()
        print("Paired coordination route, preview and usage verified without dispatch")
    }

    func testScreenOneFrame() async throws {
        _ = try ticket("Screen")
        let primary = try await existing("primary", ["screen"])
        let inventory = try await Node(primary).screens()
        XCTAssertTrue(inventory.permitted)
        let display = try XCTUnwrap(inventory.displays.first)
        let feed = ScreenFeed()
        let started = Date()
        let watch = Task { await feed.watch(display, device: primary, profile: .economy) }
        defer { watch.cancel(); feed.stop() }
        for _ in 0..<200 {
            if feed.frame != nil || feed.errorMessage != nil { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let dimensions = try XCTUnwrap(feed.frame?.size)
        XCTAssertGreaterThan(min(dimensions.width, dimensions.height), 0)
        XCTAssertLessThanOrEqual(max(dimensions.width, dimensions.height), 768)
        print("Workspace screen first frame ms", Int(-started.timeIntervalSinceNow * 1000))
        feed.stop()
        watch.cancel()
        await watch.value
        XCTAssertNil(feed.frame)
    }

    func testDeliveryRoundTrip() async throws {
        let nonce = try ticket("Files")
        let source = try await existing("primary", ["files", "upload"])
        let target = try await existing("host", ["files", "upload"])
        let name = "Workspace-check-\(nonce).txt"
        let payload = Data(String(repeating: "Workspace \(nonce) · 手机交付验证\n", count: 4700).utf8)
        let root = URL.cachesDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        var url = root.appending(path: name)
        try payload.write(to: url, options: .withoutOverwriting)
        let downloads = Downloads(cache: root.appending(path: "local", directoryHint: .isDirectory))
        for device in [source, target] {
            try await Uploads.send(url, name: name, device: device) { _, _ in }
            let list = try await Node(device).deliveries()
            let record = try XCTUnwrap(list.first { $0.name == name })
            url = try await downloads.fetch(record, device: device) { _ in }
            XCTAssertEqual(try Data(contentsOf: url), payload)
            XCTAssertTrue(QLPreviewController.canPreview(url as NSURL))
            print("Workspace transfer verified", device.role, payload.count)
        }
    }

    /// The test only moves its own random file. It never selects a user's existing file.
    func testPairedDirectCopy() async throws {
        let nonce = try ticket("Relay")
        let source = try await existing("primary", ["files", "upload"])
        let target = try await existing("host", ["files", "upload"])
        let origin = try Node(source)
        let receiver = try Node(target)
        let sourceStatus = try await origin.status()
        let targetStatus = try await receiver.status()
        guard sourceStatus.cacheTargets?.contains(target.cacheMarker) == true, targetStatus.cacheReceiver == true
        else { throw NodeError.forbidden }
        let name = "Workspace-relay-check-\(nonce).txt"
        let payload = Data(String(repeating: "Workspace \(nonce)\n", count: 24300).utf8)
        let root = URL.cachesDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: name)
        try payload.write(to: url, options: .withoutOverwriting)
        let hash = try Downloads.checksum(url)
        let initial = try await origin.deliveries()
        guard !initial.contains(where: { $0.name == name }) else { throw NodeError.integrity }
        try await Uploads.send(url, name: name, device: source) { _, _ in }
        let originals = try await origin.deliveries()
        guard let sample = originals.first(where: {
            $0.cache == nil && $0.name == name && $0.sha256 == hash && $0.size == Int64(payload.count)
        }) else { throw NodeError.integrity }
        try await Node.copy(sample, from: source, to: target, days: 1)
        var ready: CacheRecord?
        for _ in 0..<50 {
            let copies = try await receiver.copies()
            if let copy = copies.first(where: { $0.matches(sample, from: source) && $0.complete }) {
                ready = copy
                break
            }
            try await Task.sleep(for: .milliseconds(700))
        }
        guard let ready else { throw WorkFailure(code: "timeout") }
        do {
            let list = try await receiver.deliveries()
            let copy = try XCTUnwrap(list.first { file in
                file.cache?.matches(sample, from: source, copy: file, now: Date().timeIntervalSince1970) == true
            })
            let downloads = Downloads(cache: root.appending(path: "local", directoryHint: .isDirectory))
            let file = try await downloads.fetch(copy, device: target) { _ in }
            XCTAssertEqual(try Data(contentsOf: file), payload)
            XCTAssertTrue(QLPreviewController.canPreview(file as NSURL))
        } catch {
            try? await receiver.removeCopy(ready.id)
            throw error
        }
        try await receiver.removeCopy(ready.id)
        let remaining = try await receiver.copies()
        XCTAssertFalse(remaining.contains { $0.id == ready.id })
        print("Pinned direct copy verified and temporary replica removed", payload.count)
    }

    func testScopedReviewDenialAndAnswer() async throws {
        let nonce = try ticket("Review")
        let device = try await existing("primary", ["review"])
        let node = try Node(device)
        for kind in ["permission", "question"] {
            var matched: AgentReview?
            for _ in 0..<32 {
                let items = try await node.reviews()
                matched = items.first {
                    $0.state == "pending" && $0.kind == kind && $0.job == nil &&
                    ($0.detail == "git status --short # \(nonce)" || $0.questions.first?.text == "Workspace check \(nonce)")
                }
                if matched != nil { break }
                try await Task.sleep(for: .milliseconds(350))
            }
            let request = try XCTUnwrap(matched)
            if kind == "permission" {
                guard request.tool == "Codex CLI", request.detail == "git status --short # \(nonce)" else {
                    throw NodeError.reply
                }
                try await node.respond(to: request, with: ReviewReply(action: "deny"))
            } else {
                guard request.tool == "Claude Code", request.questions.count == 1,
                      request.questions.first?.text == "Workspace check \(nonce)" else { throw NodeError.reply }
                var draft = ReviewDraft()
                draft.choose("iOS", for: request.questions[0])
                try await node.respond(to: request, with: try XCTUnwrap(draft.answer(request)))
            }
        }
    }
}
#endif
