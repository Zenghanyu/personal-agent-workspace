import XCTest
import SwiftUI
@testable import Workspace

final class TerminalTests: XCTestCase {
    func testClamp() {
        XCTAssertEqual(WindowSize(cols: -1, rows: 5000), WindowSize(cols: 10, rows: 200))
    }

    #if targetEnvironment(simulator)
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
            for _ in 0..<50 {
                if link.state == .ready && link.terminal != nil { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            XCTAssertEqual(link.state, .ready)
            terminal.insertText("printf 'DISPLAY_%s\\n' OK")
            link.key("\r")
            for _ in 0..<50 {
                if terminal.getTerminal().getBufferAsData().range(of: Data("DISPLAY_OK".utf8)) != nil { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            XCTAssertNotNil(terminal.getTerminal().getBufferAsData().range(of: Data("DISPLAY_OK".utf8)))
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
            try await Task.sleep(for: .seconds(15))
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
    #endif
}
