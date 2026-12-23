import SwiftUI

struct ShellList: View {
    let device: Device
    var project: String?
    @State private var shells: [Shell] = []
    @State private var selected: Shell?
    @State private var ending: Shell?
    @State private var title = ""
    @State private var adding = false
    @State private var busy = false
    @State private var failure: String?
    @State private var loaded = false

    var body: some View {
        List {
            if let failure { Text(failure).foregroundStyle(.red) }
            Section {
                ForEach(shells) { shell in
                    Button { if shell.alive { selected = shell } } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "terminal.fill").font(.title2)
                                .foregroundStyle(shell.alive ? Color.indigo : .secondary)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(shell.title).font(.headline)
                                let state = shell.alive ? (shell.attached ? "已连接" : "可重连") : "已退出"
                                Text([state, shell.project].compactMap { $0 }.joined(separator: " · "))
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if shell.alive { Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary) }
                        }.padding(.vertical, 5).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                        .accessibilityIdentifier("openShell-" + shell.id)
                        .swipeActions { Button("结束", role: .destructive) { ending = shell } }
                }
                Button { newShell() } label: { Label("新建终端", systemImage: "plus.circle") }
            } header: {
                Text(project ?? device.name)
            } footer: {
                Text("返回或切换应用会断开连接，终端继续运行。向左滑动可结束会话。终端以该设备的系统用户身份执行命令。")
                if device.platform == "Windows" {
                    Text("Windows 节点关闭时会结束 PowerShell 会话。重连时仅回放近期的纯文本记录。")
                }
            }.disabled(busy)
            if busy || !loaded { ProgressView().frame(maxWidth: .infinity) }
        }
        .navigationTitle("终端")
        .navigationBarTitleDisplayMode(.inline)
        .task { await refresh() }
        .refreshable { await refresh() }
        .navigationDestination(item: $selected) { shell in
            TerminalPage(device: device, shell: shell)
                .id(device.client + "/" + shell.id)
        }
        .alert("新建终端", isPresented: $adding) {
            TextField("会话名称", text: $title)
            Button("取消", role: .cancel) {}
            Button("打开") { Task { await create() } }.disabled(title.isEmpty || title.count > 64)
        } message: { Text(project ?? device.name) }
        .confirmationDialog("结束后，正在运行的命令可能会中断。", isPresented: Binding(
            get: { ending != nil }, set: { if !$0 { ending = nil } }
        ), titleVisibility: .visible, presenting: ending) { shell in
            Button("结束 \(shell.title)", role: .destructive) { Task { await remove(shell) } }
        }
    }

    private func newShell() {
        title = (project ?? "终端") + " \(shells.count + 1)"
        adding = true
    }
    @MainActor private func refresh() async {
        defer { loaded = true }
        do {
            let all = try await Node(device).listShells()
            shells = all.filter { project == nil || $0.project == project }
            failure = nil
        } catch { if !Task.isCancelled { failure = error.localizedDescription } }
    }
    @MainActor private func create() async {
        busy = true
        defer { busy = false }
        do {
            let shell = try await Node(device).createShell(title: title, project: project)
            shells.insert(shell, at: 0)
            selected = shell
            failure = nil
        } catch { failure = error.localizedDescription }
    }
    @MainActor private func remove(_ shell: Shell) async {
        do {
            try await Node(device).delete("terminals/" + shell.id)
            await refresh()
        } catch { failure = error.localizedDescription }
    }
}

struct TerminalPage: View {
    let device: Device
    let shell: Shell
    @Environment(\.scenePhase) private var phase
    @Environment(\.verticalSizeClass) private var heightClass
    @StateObject private var link = ShellConnection()
    @State private var retry = 0
    @State private var showingHistory = false
    @State private var editingLine = false
    @AppStorage("terminalFont") private var fontSize = 13.0

    private let keys = [("Esc", "\u{1b}"), ("Tab", "\t"), ("^C", "\u{03}"), ("^D", "\u{04}"),
                        ("^L", "\u{0c}"), ("↑", "\u{1b}[A"), ("↓", "\u{1b}[B"),
                        ("←", "\u{1b}[D"), ("→", "\u{1b}[C"), ("⌅", "\r")]

    private var splitEditor: Bool {
        heightClass == .compact && editingLine && link.state != .denied && link.state != .ended
    }

    private var display: some View {
        VStack(spacing: 0) {
            HStack {
                Circle().fill(link.state == .ready ? Color.mint : .orange).frame(width: 8, height: 8)
                Text(link.state.rawValue)
                    .accessibilityIdentifier("terminalConnection")
                Text(device.name).lineLimit(1)
                Spacer()
                if splitEditor {
                    Text(shell.title).lineLimit(1)
                } else {
                    Text("\(link.dimensions.cols) × \(link.dimensions.rows)").monospacedDigit()
                }
                if link.state == .offline {
                    Button("重连") { retry += 1 }.tint(.mint)
                }
            }.font(.caption).padding(.horizontal, 12).padding(.vertical, 8).foregroundStyle(.secondary)
            if link.state == .denied {
                ContentUnavailableView("终端访问已关闭", systemImage: "lock",
                                       description: Text("请返回工作台，核对这台电脑的配对和终端权限。"))
                    .accessibilityIdentifier("terminalAccessRevoked")
            } else {
                TerminalSurface(link: link, size: fontSize)
                    .padding(.horizontal, 5).allowsHitTesting(link.state == .ready && !editingLine)
            }
        }
    }

    var body: some View {
        // Keep the same terminal and input views when rotating with the keyboard open.
        let layout = splitEditor ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
        layout {
            display
            if editingLine && link.state != .denied && link.state != .ended {
                TerminalLinePanel(link: link) { editingLine = false }
                    .frame(width: splitEditor ? 344 : nil)
            } else {
                controls
            }
        }
        .background(Color.black)
        .environment(\.colorScheme, .dark)
        .navigationTitle(shell.title).navigationBarTitleDisplayMode(.inline)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .toolbarBackground(Color.black, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbar(splitEditor ? .hidden : .visible, for: .navigationBar)
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            Menu {
                Button("查看历史输出", systemImage: "doc.plaintext") { showingHistory = true }
                Button("放大字号", systemImage: "plus.magnifyingglass") { fontSize = min(26, fontSize + 1) }
                Button("缩小字号", systemImage: "minus.magnifyingglass") { fontSize = max(9, fontSize - 1) }
                Button("重新连接", systemImage: "arrow.clockwise") { retry += 1 }
            } label: { Label("终端设置", systemImage: "ellipsis.circle") }
            .disabled(link.state == .denied || link.state == .ended)
        }
        .task(id: "\(phase)-\(retry)") {
            if phase == .active { await link.watch(shell, device: device) }
            else { link.stop() }
        }
        .onDisappear { link.stop() }
        .onChange(of: link.state) { _, state in
            if state == .denied || state == .ended {
                editingLine = false
                showingHistory = false
            }
        }
        .sheet(isPresented: $showingHistory) { TerminalHistory(device: device, shell: shell) }
    }

    var controls: some View {
        HStack(spacing: 8) {
            Button {
                guard let terminal = link.terminal else { return }
                if terminal.isFirstResponder { _ = terminal.resignFirstResponder() }
                else { _ = terminal.becomeFirstResponder() }
            } label: {
                Image(systemName: "keyboard").frame(width: 34, height: 40)
            }.accessibilityLabel("切换键盘")
            .disabled(link.state != .ready)
            Button {
                _ = link.terminal?.resignFirstResponder()
                editingLine = true
            } label: {
                Image(systemName: link.draft.text.isEmpty ? "square.and.pencil" : "pencil.circle.fill")
                    .foregroundStyle(link.draft.text.isEmpty ? Color.white : Color.mint)
                    .frame(width: 36, height: 40)
            }
            .accessibilityLabel(link.draft.text.isEmpty ? "编辑单行输入" : "继续编辑草稿")
            .accessibilityIdentifier("terminalLineEditor")
            .disabled(link.state == .ended || link.state == .denied)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(keys, id: \.0) { key in
                        Button { link.key(key.1) } label: {
                            Text(key.0).font(.system(.callout, design: .monospaced)).frame(minWidth: 39, minHeight: 38)
                                .background(Color.white.opacity(0.13), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
            }.disabled(link.state != .ready)
        }.padding(.horizontal, 9).padding(.vertical, 6)
            .tint(.white).background(.ultraThinMaterial)
    }
}

private struct TerminalLinePanel: View {
    @ObservedObject var link: ShellConnection
    let close: () -> Void
    @State private var composing = false
    @Environment(\.verticalSizeClass) private var heightClass

    private var status: String {
        if link.draft.pending != nil { return "正在发出…" }
        if link.draft.needsReview { return "发送时连接中断，内容可能已送达。请先核对终端回显。" }
        if let issue = link.draft.issue { return issue }
        if link.state != .ready { return "草稿保留在本页，连接后请手动输入。" }
        if link.draft.sent { return "已发出，请查看终端回显。" }
        if composing { return "请先确认输入法候选字。" }
        return "可在这里粘贴或编辑一行文字。请勿输入密码。"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: heightClass == .compact ? 4 : 8) {
            Text(status)
                .font(.caption).foregroundStyle(link.draft.needsReview || link.draft.issue != nil
                                               ? Color.orange : Color.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("terminalDraftStatus")
            TerminalTextInput(text: Binding(get: { link.draft.text }, set: { link.editDraft($0) }),
                              composing: $composing, editable: link.draft.pending == nil)
                .frame(height: heightClass == .compact ? 42 : 72)
                .background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
            HStack(spacing: 12) {
                Button(action: close) {
                    Image(systemName: "chevron.down").frame(width: 32, height: 40)
                }.accessibilityLabel("收起编辑框").accessibilityIdentifier("terminalLineClose")
                Button("清空") { link.editDraft("") }
                    .disabled(link.draft.text.isEmpty || link.draft.pending != nil || composing)
                Spacer(minLength: 0)
                if link.draft.needsReview {
                    Button("已核对终端") { link.checkedTerminal() }
                        .buttonStyle(.bordered).disabled(link.state != .ready)
                } else {
                    Group {
                        Button("仅输入") { link.sendDraft(enter: false) }
                            .accessibilityIdentifier("terminalLineInsert")
                        Button("输入并回车") { link.sendDraft(enter: true) }
                            .accessibilityIdentifier("terminalLineEnter")
                    }.buttonStyle(.bordered)
                        .disabled(link.state != .ready || !link.draft.canSend || composing)
                }
            }.font(.subheadline.weight(.medium)).tint(.mint)
        }
        .padding(.horizontal, 12).padding(.vertical, heightClass == .compact ? 4 : 8)
        .background(.ultraThinMaterial)
    }
}

/// Retain the user's exact punctuation and let the system IME finish before sending.
private struct TerminalTextInput: UIViewRepresentable {
    @Binding var text: String
    @Binding var composing: Bool
    let editable: Bool

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: TerminalTextInput
        init(_ parent: TerminalTextInput) { self.parent = parent }

        func textViewDidChange(_ view: UITextView) {
            parent.composing = view.markedTextRange != nil
            parent.text = view.text
        }

        func textViewDidChangeSelection(_ view: UITextView) {
            let marked = view.markedTextRange != nil
            if parent.composing != marked { parent.composing = marked }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.text = text
        view.isEditable = editable
        view.backgroundColor = .clear
        view.textColor = .white
        view.tintColor = .systemMint
        view.font = .monospacedSystemFont(ofSize: 15, weight: .regular)
        view.textContainerInset = UIEdgeInsets(top: 9, left: 6, bottom: 9, right: 6)
        view.autocapitalizationType = .none
        view.autocorrectionType = .no
        view.spellCheckingType = .no
        view.smartQuotesType = .no
        view.smartDashesType = .no
        view.smartInsertDeleteType = .no
        view.keyboardAppearance = .dark
        view.accessibilityLabel = "终端草稿"
        view.accessibilityIdentifier = "terminalLineText"
        view.delegate = context.coordinator
        DispatchQueue.main.async { [weak view] in
            if let view, view.isEditable, view.window != nil { view.becomeFirstResponder() }
        }
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.parent = self
        if view.isEditable != editable { view.isEditable = editable }
        if view.markedTextRange == nil && view.text != text { view.text = text }
    }

    static func dismantleUIView(_ view: UITextView, coordinator: Coordinator) {
        view.delegate = nil
        _ = view.resignFirstResponder()
        view.text = ""
    }
}

private struct TerminalHistory: View {
    let device: Device
    let shell: Shell
    @Environment(\.dismiss) private var dismiss
    @State private var output: String?
    var body: some View {
        NavigationStack {
            ScrollView([.horizontal, .vertical]) {
                if let output {
                    Text(verbatim: output).font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled).fixedSize().padding()
                } else { ProgressView() }
            }
            .navigationTitle("终端历史").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("完成") { dismiss() } }
            .task {
                do { output = try await Node(device).scrollback(shell) }
                catch { output = error.localizedDescription }
            }
        }
    }
}
