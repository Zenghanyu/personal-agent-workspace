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
    @StateObject private var link = ShellConnection()
    @State private var retry = 0
    @State private var showingHistory = false
    @AppStorage("terminalFont") private var fontSize = 13.0

    private let keys = [("Esc", "\u{1b}"), ("Tab", "\t"), ("^C", "\u{03}"), ("^D", "\u{04}"),
                        ("^L", "\u{0c}"), ("↑", "\u{1b}[A"), ("↓", "\u{1b}[B"),
                        ("←", "\u{1b}[D"), ("→", "\u{1b}[C"), ("⌅", "\r")]

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Circle().fill(link.state == .ready ? Color.mint : .orange).frame(width: 8, height: 8)
                Text(link.state.rawValue)
                Text(device.name).lineLimit(1)
                Spacer()
                Text("\(link.dimensions.cols) × \(link.dimensions.rows)").monospacedDigit()
                if link.state == .offline {
                    Button("重连") { retry += 1 }.tint(.mint)
                }
            }.font(.caption).padding(.horizontal, 12).padding(.vertical, 8).foregroundStyle(.secondary)
            TerminalSurface(link: link, size: fontSize)
                .padding(.horizontal, 5).allowsHitTesting(link.state == .ready)
            controls
        }
        .background(Color.black)
        .environment(\.colorScheme, .dark)
        .navigationTitle(shell.title).navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            Menu {
                Button("查看历史输出", systemImage: "doc.plaintext") { showingHistory = true }
                Button("放大字号", systemImage: "plus.magnifyingglass") { fontSize = min(26, fontSize + 1) }
                Button("缩小字号", systemImage: "minus.magnifyingglass") { fontSize = max(9, fontSize - 1) }
                Button("重新连接", systemImage: "arrow.clockwise") { retry += 1 }
            } label: { Label("终端设置", systemImage: "ellipsis.circle") }
        }
        .task(id: "\(phase)-\(retry)") {
            if phase == .active { await link.watch(shell, device: device) }
            else { link.stop() }
        }
        .onDisappear { link.stop() }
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
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(keys, id: \.0) { key in
                        Button { link.key(key.1) } label: {
                            Text(key.0).font(.system(.callout, design: .monospaced)).frame(minWidth: 39, minHeight: 38)
                                .background(Color.white.opacity(0.13), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
            }
        }.padding(.horizontal, 9).padding(.vertical, 6).disabled(link.state != .ready)
            .tint(.white).background(.ultraThinMaterial)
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
