import SwiftTerm
import SwiftUI

@MainActor
final class ShellConnection: NSObject, ObservableObject, @preconcurrency TerminalViewDelegate {
    enum State: String {
        case connecting = "连接中", ready = "已连接", offline = "连接中断", ended = "会话已结束"
        case denied = "终端授权已撤回"
    }

    @Published private(set) var state = State.connecting
    @Published private(set) var dimensions = WindowSize(cols: 80, rows: 24)
    @Published private(set) var draft = TerminalDraft()
    private struct Outgoing {
        let frame: URLSessionWebSocketTask.Message
        let draftID: UUID?
    }
    private var stream: URLSessionWebSocketTask?
    private var outbox: AsyncStream<Outgoing>.Continuation?
    private var generation = UUID()
    private var hasConnected = false
    weak var terminal: TerminalView?

    func stop() {
        generation = UUID()
        disconnect()
    }

    private func disconnect() {
        draft.disconnected()
        _ = terminal?.resignFirstResponder()
        outbox?.finish()
        outbox = nil
        stream?.cancel(with: .goingAway, reason: nil)
        stream = nil
        if state != .ended && state != .denied { state = .offline }
    }

    func watch(_ shell: Shell, device: Device) async {
        guard !Task.isCancelled, state != .denied, state != .ended else { return }
        disconnect()
        let attempt = UUID()
        generation = attempt
        while terminal == nil && generation == attempt && !Task.isCancelled {
            do { try await Task.sleep(for: .milliseconds(30)) } catch { return }
        }
        var failures = 0
        while generation == attempt && !Task.isCancelled {
            state = .connecting
            do {
                let node = try Node(device)
                if failures > 0 || hasConnected {
                    let shells = try await node.listShells()
                    guard generation == attempt && !Task.isCancelled else { return }
                    guard let current = shells.first(where: { $0.id == shell.id }), current.alive,
                          current.project == shell.project, current.created == shell.created else {
                        draft = TerminalDraft()
                        state = .ended
                        return
                    }
                }
                let socket = try node.connect(shell, size: dimensions)
                stream = socket
                let messages = AsyncStream<Outgoing>.makeStream(bufferingPolicy: .bufferingOldest(256))
                outbox = messages.continuation
                let sender = Task {
                    do {
                        for await item in messages.stream {
                            guard !Task.isCancelled, generation == attempt, socket === stream else { return }
                            try await socket.send(item.frame)
                            if let id = item.draftID, !Task.isCancelled, generation == attempt, socket === stream {
                                // A local write does not confirm execution on the remote shell.
                                draft.didWrite(id)
                            }
                        }
                    } catch { socket.cancel(with: .goingAway, reason: nil) }
                }
                defer {
                    sender.cancel()
                    messages.continuation.finish()
                    socket.cancel(with: .goingAway, reason: nil)
                    withExtendedLifetime(node) {}
                }
                try await withTaskCancellationHandler {
                    while generation == attempt && !Task.isCancelled {
                        let frame = try await socket.receive()
                        guard generation == attempt && !Task.isCancelled else { return }
                        guard socket === stream else { throw CancellationError() }
                        if case .data(let bytes) = frame {
                            if state != .ready {
                                hasConnected = true
                                failures = 0
                                state = .ready
                                enqueue(dimensions.message)
                            }
                            terminal?.feed(byteArray: Array(bytes)[...])
                        }
                    }
                } onCancel: {
                    socket.cancel(with: .goingAway, reason: nil)
                }
            } catch {
                if generation != attempt || Task.isCancelled { return }
                disconnect()
                switch error {
                case NodeError.unauthorized, NodeError.forbidden:
                    draft = TerminalDraft()
                    state = .denied
                    return
                default: break
                }
                failures += 1
                guard failures <= 4 else { return }
                do { try await Task.sleep(for: .seconds(1 << failures)) } catch { return }
            }
        }
    }

    func key(_ text: String) { enqueue(.data(Data(text.utf8))) }

    func editDraft(_ value: String) {
        guard state != .denied, state != .ended else { return }
        draft.edit(value)
    }
    func checkedTerminal() { draft.checkedTerminal() }

    func sendDraft(enter: Bool) {
        guard state == .ready, stream != nil, outbox != nil,
              let request = draft.prepare(enter: enter) else { return }
        enqueue(.data(request.bytes), draftID: request.id)
    }

    private func enqueue(_ frame: URLSessionWebSocketTask.Message, draftID: UUID? = nil) {
        guard state == .ready, let outbox else { return }
        // If a slow connection fills the queue, discard that connection's input.
        // Never replay keystrokes on a new socket.
        guard case .enqueued = outbox.yield(Outgoing(frame: frame, draftID: draftID)) else {
            disconnect()
            return
        }
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        let next = WindowSize(cols: newCols, rows: newRows)
        guard dimensions != next else { return }
        Task { @MainActor in
            self.dimensions = next
            enqueue(next.message)
        }
    }

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        let bytes = Data(data)
        for offset in stride(from: 0, to: bytes.count, by: 32768) {
            enqueue(.data(bytes.subdata(in: offset..<min(offset + 32768, bytes.count))))
        }
    }

    // Remote escape sequences cannot open URLs or touch the system clipboard.
    func clipboardCopy(source: TerminalView, content: Data) {}
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func setTerminalTitle(source: TerminalView, title: String) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    func bell(source: TerminalView) {}
}

struct TerminalSurface: UIViewRepresentable {
    let link: ShellConnection
    let size: Double

    func makeUIView(context: Context) -> TerminalView {
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 350, height: 400))
        view.terminalDelegate = link
        link.terminal = view
        view.font = .monospacedSystemFont(ofSize: size, weight: .regular)
        view.nativeBackgroundColor = .black
        view.nativeForegroundColor = .init(white: 0.94, alpha: 1)
        view.caretColor = .systemMint
        view.keyboardAppearance = .dark
        view.inputAccessoryView = nil
        view.accessibilityIdentifier = "terminalSurface"
        let terminal = view.getTerminal()
        // A steady caret marks the remote insertion point even while the
        // blinking iOS caret is active in the local line editor.
        terminal.setCursorStyle(.steadyBlock)
        link.sizeChanged(source: view, newCols: terminal.cols, newRows: terminal.rows)
        return view
    }

    func updateUIView(_ view: TerminalView, context: Context) {
        if view.font.pointSize != size {
            view.font = .monospacedSystemFont(ofSize: size, weight: .regular)
        }
    }

    static func dismantleUIView(_ view: TerminalView, coordinator: ()) {
        _ = view.resignFirstResponder()
        view.terminalDelegate = nil
        view.updateUiClosed()
    }
}
