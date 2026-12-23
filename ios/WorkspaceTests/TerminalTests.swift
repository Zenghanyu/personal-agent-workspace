import XCTest
import SwiftUI
@testable import Workspace

final class TerminalTests: XCTestCase {
    func testLineEncodingIsLiteralAndOnlyExplicitEnterAppendsReturn() throws {
        var draft = TerminalDraft()
        XCTAssertNil(draft.prepare(enter: true))
        let content = "  终端输入 'hello' -- 📱  "
        draft.edit(content)
        let insert = try XCTUnwrap(draft.prepare(enter: false))
        XCTAssertEqual(insert.bytes, Data(content.utf8))
        XCTAssertNil(draft.prepare(enter: true))
        draft.edit("different")
        XCTAssertEqual(draft.text, content)
        draft.didWrite(UUID())
        XCTAssertFalse(draft.canSend)
        draft.didWrite(insert.id)
        XCTAssertTrue(draft.sent && draft.text.isEmpty)
        draft.edit(content)
        let submit = try XCTUnwrap(draft.prepare(enter: true))
        XCTAssertEqual(submit.bytes, Data((content + "\r").utf8))
    }

    func testPastedControlsAreNeverSilentlyRemovedOrSent() {
        var draft = TerminalDraft()
        for control in ["\n", "\r", "\r\n", "\u{0}", "\t", "\u{1b}", "\u{7f}", "\u{85}",
                        "\u{9b}", "\u{2028}", "\u{2029}", "\u{202e}", "\u{2066}"] {
            let input = "partial" + control + "tail"
            draft.edit(input)
            XCTAssertNotNil(draft.issue)
            XCTAssertNil(draft.prepare(enter: false))
            XCTAssertNil(draft.prepare(enter: true))
            XCTAssertEqual(draft.text, input)
        }
        draft.edit(String(repeating: "🙂", count: TerminalDraft.limit / 4))
        XCTAssertTrue(draft.canSend)
        draft.edit(draft.text + "x")
        XCTAssertFalse(draft.canSend)
    }

    @MainActor func testUncertainWritesNeedReviewAndAreNeverReplayed() throws {
        let link = ShellConnection()
        link.editDraft("手动确认")
        link.stop()
        link.sendDraft(enter: true)
        XCTAssertNil(link.draft.pending)
        XCTAssertEqual(link.draft.text, "手动确认")
        var draft = link.draft
        let first = try XCTUnwrap(draft.prepare(enter: true))
        draft.disconnected()
        draft.disconnected()
        XCTAssertTrue(draft.needsReview)
        XCTAssertNil(draft.prepare(enter: true))
        XCTAssertNil(draft.prepare(enter: false))
        draft.checkedTerminal()
        let second = try XCTUnwrap(draft.prepare(enter: false))
        XCTAssertNotEqual(first.id, second.id)
        draft.didWrite(first.id)
        XCTAssertEqual(draft.pending, second.id)
        XCTAssertEqual(draft.text, "手动确认")
        draft.didWrite(second.id)
        XCTAssertTrue(draft.text.isEmpty)
    }

    #if targetEnvironment(simulator)
    @MainActor func testPrepareTerminalLineUI() async throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Workspace Terminal QA"
        else { throw XCTSkip("A dedicated terminal simulator is required") }
        let fleet = Fleet()
        let invite = try disposableInvite("WorkspaceTerminalUI.json")
        guard fleet.devices.isEmpty, invite.name == "Workspace Terminal QA", invite.grants == ["terminal"],
              try invite.address.checkedURL().host == "127.0.0.1" else { throw NodeError.invite }
        try await fleet.pair(invite)
        let device = try XCTUnwrap(fleet.devices.first)
        let shell = try await Node(device).createShell(title: "Line QA")
        XCTAssertTrue(shell.alive)
        // Terminal-only pairings have no assistant host or mode. Verify a fresh
        // Fleet can load the same client here and launch the app again in XCUITest.
        XCTAssertTrue(UserDefaults.standard.synchronize())
        let restored = Fleet()
        XCTAssertNil(restored.host)
        XCTAssertEqual(restored.devices, [device])
        let pair = try XCTUnwrap(restored.devices.first)
        let shells = try await Node(pair).listShells()
        XCTAssertEqual(shells.first?.id, shell.id)
    }
    #endif

    func testClamp() {
        XCTAssertEqual(WindowSize(cols: -1, rows: 5000), WindowSize(cols: 10, rows: 200))
    }

    func testMacPTY() async throws { try await exercise("WorkspaceMacPTY.json") }
    func testLinuxPTY() async throws { try await exercise("WorkspaceLinuxPTY.json") }

    @MainActor
    func testTerminalSurfaceRendersEcho() async throws {
        let invite = try disposableInvite("WorkspaceRenderPTY.json")
        let (device, token, _) = try await Node.enroll(invite, name: "render-smoke")
        try device.credential.save(token)
        defer { try? device.credential.remove() }
        let node = try Node(device)
        do {
            let shell = try await node.createShell(title: "Renderer")
            let link = ShellConnection()
            let controller = UIHostingController(rootView: TerminalSurface(link: link, size: 13))
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene)
            window.rootViewController = controller
            window.isHidden = false
            defer { window.isHidden = true; window.rootViewController = nil }
            controller.view.layoutIfNeeded()
            for _ in 0..<20 {
                if link.terminal != nil { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            let terminal = try XCTUnwrap(link.terminal)
            let loop = Task { await link.watch(shell, device: device) }
            defer { link.stop(); loop.cancel() }
            for _ in 0..<180 {
                if link.state == .ready && link.terminal != nil { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            XCTAssertEqual(link.state, .ready)
            terminal.insertText("printf 'DISPLAY_%s\\n' OK")
            link.key("\r")
            for _ in 0..<120 {
                if terminal.getTerminal().getBufferAsData().range(of: Data("DISPLAY_OK".utf8)) != nil { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            XCTAssertNotNil(terminal.getTerminal().getBufferAsData().range(of: Data("DISPLAY_OK".utf8)))
            #if targetEnvironment(simulator)
            if ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Workspace Terminal QA" {
                // Stop before sending. Reattaching must not type the retained line.
                link.editDraft("printf 'DRAFT_%s\\n'")
                link.stop()
                loop.cancel()
                await loop.value
                link.sendDraft(enter: true)
                XCTAssertNil(link.draft.pending)
                let again = Task { await link.watch(shell, device: device) }
                defer { link.stop(); again.cancel() }
                for _ in 0..<100 {
                    if link.state == .ready { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
                XCTAssertEqual(link.state, .ready)
                let before = try await node.scrollback(shell)
                XCTAssertFalse(before.contains("DRAFT_"))
                XCTAssertEqual(link.draft.text, "printf 'DRAFT_%s\\n'")
                link.sendDraft(enter: false)
                link.sendDraft(enter: true)
                for _ in 0..<60 {
                    if try await node.scrollback(shell).contains("DRAFT_") { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
                let inserted = try await node.scrollback(shell)
                XCTAssertEqual(inserted.components(separatedBy: "DRAFT_").count, 2)
                XCTAssertTrue(link.draft.sent && link.draft.text.isEmpty)
                link.editDraft(" 工作台")
                link.sendDraft(enter: true)
                for _ in 0..<60 {
                    if try await node.scrollback(shell).contains("DRAFT_工作台") { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
                let sent = try await node.scrollback(shell)
                XCTAssertEqual(sent.components(separatedBy: "DRAFT_工作台").count, 2)
                // A new shell with the old title must never inherit the old draft.
                link.editDraft("STALE_NEVER_SEND")
                link.stop()
                again.cancel()
                await again.value
                try await node.delete("terminals/" + shell.id)
                let replacement = try await node.createShell(title: shell.title)
                XCTAssertNotEqual(replacement.id, shell.id)
                let reopen = Task { await link.watch(shell, device: device) }
                defer { link.stop(); reopen.cancel() }
                for _ in 0..<60 {
                    if link.state == .ended { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
                XCTAssertEqual(link.state, .ended)
                XCTAssertTrue(link.draft.text.isEmpty)
                link.editDraft("STALE_NEVER_SEND")
                link.sendDraft(enter: true)
                XCTAssertTrue(link.draft.text.isEmpty)
                let blank = try await node.scrollback(replacement)
                XCTAssertFalse(blank.contains("STALE_NEVER_SEND"))
            }
            #endif
            withExtendedLifetime(controller) {}
        } catch {
            try? await node.delete("pair")
            throw error
        }
        try await node.delete("pair")
    }

    private func exercise(_ file: String) async throws {
        let invite = try disposableInvite(file)
        let (device, token, _) = try await Node.enroll(invite, name: "pty-smoke")
        let node = try Node(device.address, token: token)
        do {
            let shell = try await node.createShell(title: "测试会话")
            let all = try await node.listShells()
            XCTAssertEqual(all.first?.id, shell.id)
            try await attach(node, shell, first: true)
            for _ in 0..<10 {
                if try await node.listShells().first?.attached == false { break }
                try await Task.sleep(for: .milliseconds(200))
            }
            try await attach(node, shell, first: false)
            let history = try await node.scrollback(shell)
            XCTAssertTrue(history.contains("HELLO_工作台"))
            try await node.delete("terminals/" + shell.id)
            let remaining = try await node.listShells()
            XCTAssertTrue(remaining.isEmpty)
        } catch {
            try? await node.delete("pair")
            throw error
        }
        try await node.delete("pair")
    }

    private func attach(_ node: Node, _ shell: Shell, first: Bool) async throws {
        let socket = try node.connect(shell, size: WindowSize(cols: 88, rows: 24))
        let limit = Task {
            try await Task.sleep(for: .seconds(30))
            socket.cancel(with: .goingAway, reason: nil)
        }
        defer { limit.cancel(); socket.cancel(with: .normalClosure, reason: nil) }
        _ = try await socket.receive()
        let command = first
            ? "export PAW_TEST=工作台; printf 'HELLO_%s\\n' \"$PAW_TEST\"\r"
            : "printf 'AGAIN_%s\\n' \"$PAW_TEST\"\r"
        try await socket.send(.data(Data(command.utf8)))
        let marker = Data((first ? "HELLO_工作台" : "AGAIN_工作台").utf8)
        var received = Data()
        while received.range(of: marker) == nil {
            if case .data(let bytes) = try await socket.receive() { received.append(bytes) }
            if received.count > 256 * 1024 { throw NodeError.reply }
        }
    }
}
