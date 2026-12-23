#if !targetEnvironment(simulator)
import Foundation
import QuickLook
import XCTest
@testable import Workspace

/// A single-use, explicitly staged physical-device acceptance run.
/// Exercise tickets are restricted to temporary nodes with synthetic projects.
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

    // Read-only check for a restored Mac while a second pairing with the same
    // endpoint may be present. No terminal, plan, approval, or file submission.
    func testRestoredComputerAndHost() async throws {
        _ = try ticket("Recovery")
        let fleet = Fleet()
        let saved = fleet.devices
        let required: Set<String> = ["sessions", "resume", "review", "terminal", "files", "upload", "screen"]
        let candidates = saved.filter { $0.role == "primary" && required.isSubset(of: $0.grants) }
        guard candidates.count == 1, let primary = candidates.first,
              let host = fleet.host, host.role == "host", host.grants.contains("chat"),
              saved.allSatisfy({ (try? $0.address.checkedURL().host?.hasPrefix("100.")) == true })
        else { throw NodeError.identity }
        for device in saved {
            let key = try device.credential.read()
            XCTAssertFalse(key.isEmpty)
        }
        let mac = try await Node(primary).status()
        let server = try await Node(host).status()
        guard mac.id == primary.id, mac.role == primary.role, mac.version == 1,
              server.id == host.id, server.role == host.role, server.version == 1,
              Set(mac.grants) == Set(primary.grants), Set(server.grants) == Set(host.grants)
        else { throw NodeError.identity }
        let sessions: SessionCatalog = try await Node(primary).get("sessions")
        XCTAssertTrue(sessions.sessions.allSatisfy { mac.projects.contains($0.project) })
        print("Verified original primary and host. Saved keys \(saved.count), endpoint conflicts \(fleet.conflictingDevices(for: primary).count)")
        print("Project count \(mac.projects.count), session count \(sessions.sessions.count), Mac Bark \(mac.bark?.active == true), host Bark \(server.bark?.active == true)")
        print("Coordination \(mac.planTargets?.contains(host.cacheMarker) == true), cache \(mac.cacheTargets?.contains(host.cacheMarker) == true)")
        XCTAssertTrue(Fleet().devices == saved)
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

    /// Verify the host can supply both public identities without sending them to a computer.
    func testPairedHostLinkIdentity() async throws {
        _ = try ticket("LinkIdentity")
        let host = try await existing("host", ["chat", "files", "upload"])
        let address = try host.address.checkedURL()
        for purpose in LinkPurpose.allCases {
            let peer = try await Node(host).publicPeer(host, purpose: purpose)
            guard peer.id == host.id, peer.address == address.host, peer.port == address.port,
                  peer.certificate.hasPrefix("-----BEGIN CERTIFICATE-----\n"),
                  peer.certificate.hasSuffix("\n-----END CERTIFICATE-----\n")
            else { throw NodeError.identity }
        }
    }

    // Only disposable nodes may participate. The second process reconstructs
    // the temporary fleet from its own defaults and the two test keychain items.
    private func privateFleet(_ nonce: String) throws -> (Fleet, UserDefaults) {
        let domain = "Workspace.Exercise." + nonce
        let prefs = try XCTUnwrap(UserDefaults(suiteName: domain))
        let isolated = Fleet(defaults: prefs)
        let daily = Fleet().devices
        guard isolated.devices.allSatisfy({ candidate in
            candidate.name == "Exercise-\(candidate.role)-\(nonce)" &&
            !daily.contains(where: {
                $0.id == candidate.id || $0.client == candidate.client ||
                    $0.address.endpoint == candidate.address.endpoint
            })
        }) else { throw NodeError.identity }
        return (isolated, prefs)
    }

    private func retire(_ fleet: Fleet, _ nonce: String) async {
        for device in fleet.devices {
            do {
                try await fleet.unpair(device)
            } catch {
                try? await fleet.unpair(device, localOnly: true)
                XCTFail("Could not revoke a disposable device remotely")
            }
            XCTAssertTrue((try? device.credential.read()) == nil)
        }
        XCTAssertTrue(fleet.devices.isEmpty)
        UserDefaults.standard.removePersistentDomain(forName: "Workspace.Exercise." + nonce)
    }

    /// Only after both disposable servers have confirmed revocation and shut down.
    func testRetireInterruptedExercise() async throws {
        let nonce = try ticket("RetireExercise")
        let original = Fleet().devices
        let (fleet, prefs) = try privateFleet(nonce)
        guard !fleet.devices.isEmpty, fleet.devices.count <= 2,
              fleet.devices.allSatisfy({ ["primary", "host"].contains($0.role) })
        else { throw NodeError.identity }
        for device in fleet.devices {
            try await fleet.unpair(device, localOnly: true)
            XCTAssertTrue((try? device.credential.read()) == nil)
        }
        XCTAssertTrue(fleet.devices.isEmpty)
        let domain = "Workspace.Exercise." + nonce
        prefs.removePersistentDomain(forName: domain)
        XCTAssertTrue(prefs.synchronize())
        XCTAssertTrue(prefs.persistentDomain(forName: domain)?.isEmpty != false)
        XCTAssertTrue(Fleet().devices == original)
        for device in original {
            let key = try device.credential.read()
            XCTAssertFalse(key.isEmpty)
        }
    }

    func testRecoverPrivateProjectSessions() async throws {
        let nonce = try ticket("ReconnectExercise")
        let original = Fleet().devices
        let (fleet, _) = try privateFleet(nonce)
        guard fleet.devices.isEmpty else { throw NodeError.duplicate }
        do {
            for role in ["primary", "host"] {
                let invite = try disposableInvite("WorkspaceExercise-\(role).json")
                guard invite.name == "Exercise-\(role)-\(nonce)", invite.grants == ["sessions"],
                      !original.contains(where: { $0.address.endpoint == invite.endpoint })
                else { throw NodeError.invite }
                try await fleet.pair(invite)
            }
            guard let primary = fleet.devices.first(where: { $0.role == "primary" }),
                  let host = fleet.devices.first(where: { $0.role == "host" }),
                  fleet.online.count == 2, fleet.sessions.count == 2,
                  Set(fleet.sessions.map(\.id)).count == 1 else { throw NodeError.identity }
            let scope = ProjectSessions(device: primary, project: "shared")
            let (updates, path) = AsyncStream<ConnectionPath>.makeStream()
            let watch = Task { await NetworkRefresh.follow(updates) { fleet.pathRecovered() } }
            let checks = fleet.devices.map { device in Task { await fleet.observe(client: device.client) } }
            defer { watch.cancel(); checks.forEach { $0.cancel() } }
            path.yield(.unavailable)
            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(8)
            while fleet.errors[host.id] == nil && clock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            guard fleet.online[host.id] == nil else { throw NodeError.reply }
            let started = clock.now
            let restored = ConnectionPath.ready(interfaces: [1], constrained: false, expensive: false)
            path.yield(restored)
            path.yield(restored)
            while fleet.online[host.id] == nil && clock.now < started + .seconds(7) {
                try await Task.sleep(for: .milliseconds(50))
            }
            let elapsed = started.duration(to: clock.now)
            print("Phone verified host after simulated route event in \(elapsed)")
            XCTAssertLessThan(elapsed, .seconds(5))
            try await clock.sleep(until: started + .seconds(7))
            XCTAssertEqual(fleet.online.count, 2)
            XCTAssertEqual(fleet.sessions.count, 2)
            let visible = fleet.sessions.filter(scope.includes)
            guard visible.count == 1, visible.first?.device.client == primary.client,
                  visible.first?.canResume == false else { throw NodeError.identity }
            watch.cancel()
            await watch.value
            for check in checks { check.cancel(); await check.value }
        } catch {
            await retire(fleet, nonce)
            throw error
        }
        await retire(fleet, nonce)
        XCTAssertTrue(Fleet().devices == original)
    }

    func testPublishPrivatePlan() async throws {
        let nonce = try ticket("StartExercise")
        let (fleet, prefs) = try privateFleet(nonce)
        guard fleet.devices.isEmpty else { throw NodeError.duplicate }
        let original = Fleet().devices
        do {
            for role in ["primary", "host"] {
                let invite = try disposableInvite("WorkspaceExercise-\(role).json")
                let required = role == "primary" ? ["sessions", "resume", "files"] : ["chat", "files", "upload"]
                guard invite.name == "Exercise-\(role)-\(nonce)", Set(invite.grants ?? []) == Set(required),
                      !original.contains(where: { $0.address.endpoint == invite.endpoint })
                else { throw NodeError.invite }
                try await fleet.pair(invite)
            }
            let host = try XCTUnwrap(fleet.coordinator)
            let primary = try XCTUnwrap(fleet.devices.first { $0.role == "primary" })
            guard fleet.devices.count == 2, fleet.sessions.count == 1,
                  fleet.cacheTargets(from: primary).map(\.client) == [host.client] else { throw NodeError.reply }
            let targets = fleet.planTargets(on: host)
            let worker = try XCTUnwrap(targets.first {
                $0.device.client == primary.client && $0.project == "sample" && $0.tool == "OMP" && $0.offersFiles
            })
            let cloud = try XCTUnwrap(targets.first { $0.device.client == host.client && $0.tool == "OpenClaw" })
            fleet.changeRules(for: primary) { $0.set(.ask, client: primary.client, action: "resume", project: "sample") }
            fleet.changeRules(for: host) { $0.set(.automatic, client: host.client, action: "chat") }
            let first = PlanDraftStep(prompt: "合成测试。用一句中文写出手机断线后验证任务只执行一次的条件。不要使用工具。",
                                      target: worker.id)
            let second = PlanDraftStep(prompt: "Synthetic check. Do not use tools. Reply only with IOS-OK-\(nonce.prefix(8))",
                                       target: cloud.id, after: [first.id])
            let plan = try PlanLaunch(host: host, title: "QA \(nonce)", hours: 1,
                                      steps: [first, second], targets: targets, collectFiles: true, omitMemory: true) {
                target, ask in
                fleet.approval(for: target.device, action: target.action, project: target.project,
                               mode: .custom, askOnce: ask, fallback: target.action == "resume")
            }
            guard worker.checksPlanSession, let reviewed = worker.session?.updated,
                  plan.items[0].task.sessionUpdated == reviewed,
                  !plan.items[0].task.wouldStart, plan.items[0].task.collect,
                  plan.items[1].task.wouldStart else { throw NodeError.forbidden }
            guard case .submitted = try await plan.publish() else { throw NodeError.reply }
            let origin = try Node(primary), board = try Node(host)
            var waiting: WorkItem?
            for _ in 0..<50 {
                if let job = try await origin.jobs().first { waiting = job; break }
                try await Task.sleep(for: .milliseconds(500))
            }
            let job = try XCTUnwrap(waiting)
            guard job.id == plan.items[0].id, job.state == "waiting", job.project == "sample",
                  job.prompt == first.text, job.ref == worker.session?.ref, job.action == "resume",
                  try await board.jobs().isEmpty else { throw NodeError.forbidden }
            try plan.verify(try await board.plan(plan.id))
            prefs.set(plan.id, forKey: "exercise.plan")
            prefs.set(plan.items.map(\.id), forKey: "exercise.jobs")
            guard prefs.synchronize(), Fleet().devices == original else { throw NodeError.identity }
            _ = try await origin.control(.approve, for: job)
            print("One isolated OMP step approved. Dependent job had not started.")
        } catch {
            await retire(fleet, nonce)
            throw error
        }
    }

    func testRecoverPrivatePlanAndFiles() async throws {
        let nonce = try ticket("FinishExercise")
        let (fleet, prefs) = try privateFleet(nonce)
        do {
            guard fleet.devices.count == 2, let identifier = prefs.string(forKey: "exercise.plan"),
                  let ids = prefs.stringArray(forKey: "exercise.jobs"), ids.count == 2 else {
                throw NodeError.identity
            }
            await fleet.refresh()
            let host = try XCTUnwrap(fleet.coordinator)
            let primary = try XCTUnwrap(fleet.devices.first { $0.role == "primary" })
            let board = try Node(host)
            let record = try await board.plan(identifier)
            guard record.title == "QA \(nonce)", record.phase == "completed",
                  record.steps.map(\.id) == ids, record.steps[1].after == [ids[0]],
                  record.steps.allSatisfy({ $0.state == "completed" && $0.attempt == 1 }) else {
                throw NodeError.reply
            }
            var results = PlanResults()
            for (step, device) in zip(record.steps, [primary, host]) {
                let jobs = try XCTUnwrap(fleet.history[device.id])
                guard jobs.count == 1, let item = jobs.first, item.id == step.id, item.state == "completed"
                else { throw NodeError.reply }
                results.record(item, for: step, on: device)
                XCTAssertEqual(results.item(for: step, on: device), item)
            }
            let chat = try XCTUnwrap(fleet.history[host.id]?.first)
            XCTAssertEqual(chat.result?.trimmingCharacters(in: .whitespacesAndNewlines), "IOS-OK-\(nonce.prefix(8))")
            let work = try XCTUnwrap(fleet.history[primary.id]?.first)
            let answer = try XCTUnwrap(work.result)
            let files = try XCTUnwrap(fleet.deliveries[primary.client]?.outputs(of: work, tool: "OMP"))
            guard files.count == 1, let file = files.first, file.name == "Workspace.txt", !answer.isEmpty,
                  (524288...2097152).contains(file.size) else { throw NodeError.integrity }
            try await verifyTransfer(file, answer: answer, from: primary, to: host)
            try await verifyAnswerExport(work, from: primary, to: host)
            print("Recovered two real agent results, one execution per step")
        } catch {
            await retire(fleet, nonce)
            throw error
        }
        await retire(fleet, nonce)
    }

    private func verifyAnswerExport(_ preview: WorkItem, from primary: Device, to host: Device) async throws {
        let full = try await Node(primary).job(preview.id)
        let exported = try ReplyDocument(full: full, selected: preview)
        let name = ReplyDocument.filename(at: full.updated, format: .markdown)
        let target = try Node(host)
        guard try await target.deliveries().isEmpty else { throw NodeError.identity }
        try await Uploads.send(.answer(exported.bytes), name: name, device: host) { _, _ in }
        let files = try await target.deliveries()
        guard files.count == 1, let saved = files.first, saved.name == name else { throw NodeError.reply }
        let root = URL.cachesDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try await Downloads(cache: root).fetch(saved, device: host) { _ in }
        let bytes = try Data(contentsOf: url)
        let original = try XCTUnwrap(full.result)
        guard bytes == Data(original.utf8) else { throw NodeError.integrity }
        print("Verified one exported Markdown reply on the disposable VPS", bytes.count)
    }

    private func verifyTransfer(_ file: Delivery, answer: String, from primary: Device, to host: Device) async throws {
        let root = URL.cachesDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let local = Downloads(cache: root)
        let source = try await local.fetch(file, device: primary) { _ in }
        let expected = try Data(contentsOf: source)
        guard expected.starts(with: Data(answer.utf8)), QLPreviewController.canPreview(source as NSURL)
        else { throw NodeError.integrity }
        try await Node.copy(file, from: primary, to: host, days: 1, autoResume: true)
        let board = try Node(host)
        for _ in 0..<60 {
            if let replica = try await board.deliveries().first(where: {
                $0.cache?.matches(file, from: primary, copy: $0, now: Date().timeIntervalSince1970) == true
            }) {
                // Separate empty cache prevents a local hit from passing for a second download.
                let fresh = Downloads(cache: root.appending(path: "vps", directoryHint: .isDirectory))
                let received = try await fresh.fetch(replica, device: host) { _ in }
                XCTAssertTrue(try Data(contentsOf: received) == expected)
                XCTAssertTrue(QLPreviewController.canPreview(received as NSURL))
                try await board.removeCopy(replica.id)
                let remaining = try await board.copies()
                XCTAssertTrue(remaining.isEmpty)
                print("Downloaded matching task output from both devices and removed the copy", expected.count)
                return
            }
            try await Task.sleep(for: .milliseconds(500))
        }
        throw WorkFailure(code: "timeout")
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
