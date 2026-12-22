import SwiftUI

@main
struct WorkspaceApp: App {
    @StateObject private var fleet = Fleet()
    @UIApplicationDelegateAdaptor(WorkspaceNotifications.self) private var notifications
    @Environment(\.scenePhase) private var phase
    var body: some Scene {
        WindowGroup {
            TabView(selection: $fleet.selection) {
                AssistantPage().tabItem { Label("助手", systemImage: "bubble.left.and.bubble.right.fill") }
                    .badge(fleet.attentionCount).tag(0)
                DevicesPage().tabItem { Label("设备", systemImage: "desktopcomputer") }.tag(1)
                WorkspacePage().tabItem { Label("工作台", systemImage: "rectangle.split.3x1") }.tag(2)
                ActivityPage().tabItem { Label("动态", systemImage: "clock.arrow.circlepath") }.tag(3)
            }
            .tint(.indigo)
            .sheet(isPresented: $fleet.pairing) { PairDevice() }
            .modifier(NoticeObserver())
            .environmentObject(notifications)
            .environmentObject(fleet)
            .task(id: phase) {
                if phase == .active { await fleet.observe() }
            }
            .task(id: phase) {
                if phase == .active { await fleet.observeReviews() }
            }
        }
    }
}

struct Message: Identifiable {
    let id = UUID()
    let text: String
    let outgoing: Bool
}

struct DirectChat: View {
    @AppStorage("gateway") private var address = ""
    @AppStorage("thread") private var thread = ""
    @State private var messages: [Message] = []
    @State private var draft = ""
    @State private var busy = false
    @State private var failure: String?
    @FocusState private var composing: Bool
    @State private var settings = false

    var body: some View {
        NavigationStack {
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(spacing: 16) {
                        if messages.isEmpty {
                            ContentUnavailableView {
                                Label("个人工作空间", systemImage: "desktopcomputer.and.macbook")
                            } description: {
                                Text(address.isEmpty ? "连接你的 OpenClaw 网关，开始对话。" : "今天想让助手做什么？")
                            } actions: {
                                if address.isEmpty {
                                    Button("连接网关") { settings = true }.buttonStyle(.borderedProminent)
                                }
                            }.padding(.top, 90)
                        }
                        ForEach(messages) { message in
                            Text(message.text).textSelection(.enabled).padding(14)
                                .background(message.outgoing ? Color.indigo.opacity(0.15) : Color(.secondarySystemBackground),
                                            in: RoundedRectangle(cornerRadius: 18))
                                .frame(maxWidth: .infinity, alignment: message.outgoing ? .trailing : .leading)
                        }
                        if busy { ProgressView("正在等待回复") }
                        if let failure { Text(failure).foregroundStyle(.red) }
                        Color.clear.frame(height: 1).id("end")
                    }.padding()
                }
                .chatCanvas($composing)
                .onChange(of: busy) { reader.scrollTo("end") }
            }
            .safeAreaInset(edge: .bottom) {
                HStack(alignment: .bottom) {
                    TextField("给助手发消息", text: $draft, axis: .vertical)
                        .focused($composing).accessibilityIdentifier("directPrompt")
                        .lineLimit(1...6).padding(12).background(.quaternary, in: RoundedRectangle(cornerRadius: 20))
                    Button { Task { await send() } } label: {
                        Image(systemName: "arrow.up.circle.fill").font(.largeTitle)
                    }.accessibilityLabel("发送").disabled(busy || address.isEmpty || prompt.isEmpty)
                }.padding().background(.regularMaterial)
            }
            .navigationTitle("直连 OpenClaw")
            .toolbar {
                Button("新对话", systemImage: "square.and.pencil") { reset() }.disabled(busy || messages.isEmpty)
                Button("网关设置", systemImage: "server.rack") { settings = true }.disabled(busy)
            }
            .sheet(isPresented: $settings) {
                Connection(endpoint: address) { newAddress in
                    if newAddress != address { reset() }
                    address = newAddress
                    settings = false
                }
            }
        }.tint(.indigo)
    }

    private var prompt: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func reset() {
        thread = UUID().uuidString
        messages = []
        failure = nil
        draft = ""
    }

    @MainActor private func send() async {
        guard !busy, !prompt.isEmpty else { return }
        composing = false
        busy = true
        defer { busy = false }
        failure = nil
        if thread.isEmpty { thread = UUID().uuidString }
        let text = prompt
        messages.append(Message(text: text, outgoing: true))
        draft = ""
        do {
            let reply = try await Gateway(address).send(text, thread: thread)
            messages.append(Message(text: reply, outgoing: false))
        } catch {
            failure = error.localizedDescription + "。请先核对任务状态再重试。"
        }
    }
}

struct Connection: View {
    @State var endpoint: String
    let connected: (String) -> Void
    @State private var secret = ""
    @State private var busy = false
    @State private var failure: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://网关地址", text: $endpoint)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    SecureField("OpenClaw 网关令牌", text: $secret)
                } footer: {
                    Text("仅连接你信任的网关。令牌保存在此设备的钥匙串中，留空可复用已保存的令牌。")
                }
                if let failure { Text(failure).foregroundStyle(.red) }
                Button(busy ? "正在验证…" : "验证并连接") { Task { await connect() } }
                    .disabled(busy || endpoint.isEmpty)
            }
            .disabled(busy)
            .interactiveDismissDisabled(busy)
            .navigationTitle("网关设置")
            .toolbar { Button("取消") { dismiss() }.disabled(busy) }
        }
    }

    @MainActor private func connect() async {
        busy = true
        defer { busy = false }
        do {
            let gateway = try Gateway(endpoint.trimmingCharacters(in: .whitespacesAndNewlines))
            let token = try secret.isEmpty ? gateway.token() : secret
            try await gateway.verify(token)
            try gateway.save(token)
            connected(gateway.url.absoluteString)
        } catch { failure = error.localizedDescription }
    }
}
