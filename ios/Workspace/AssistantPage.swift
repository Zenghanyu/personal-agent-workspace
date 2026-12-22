import SwiftUI

private struct WorkspaceMark: View {
    let size: CGFloat

    var body: some View {
        Image(.workspaceLogo)
            .renderingMode(.original)
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
            .accessibilityLabel("Workspace")
    }
}

struct AssistantPage: View {
    @EnvironmentObject private var fleet: Fleet
    @State private var draft = ""
    @State private var openSettings = false
    @State private var showNotifications = false
    @State private var choosing = false
    @State private var busy = false
    @State private var failure: String?
    @State private var messages: [WorkItem] = []
    @State private var pending: Submission?
    @State private var revision = 0
    @FocusState private var composing: Bool
    @AppStorage("mode") private var mode: Autonomy = .autonomous
    @AppStorage("automaticChat") private var automaticChat = true
    @AppStorage("automaticResume") private var automaticResume = false

    private var conversation: Conversation { fleet.conversation }
    private var target: Device? { fleet.devices.first { $0.id == conversation.deviceID } ?? fleet.host }
    private var session: LocatedSession? { fleet.sessions.first { $0.id == conversation.ref } }
    private var prompt: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var running: Bool { messages.last?.active == true }

    var body: some View {
        NavigationStack {
            Group {
                if let request = fleet.request {
                    AssistantRequestPanel(route: request).id(request)
                } else {
                    conversationView
                }
            }
            .navigationTitle("助手").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !fleet.devices.isEmpty {
                    ToolbarItem(placement: .principal) {
                        HStack(spacing: 3) {
                            WorkspaceMark(size: 30)
                            Text("助手").font(.headline)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                ToolbarItem(placement: .topBarLeading) {
                    if fleet.request == nil {
                        Button("个人设置", systemImage: "slider.horizontal.3") { openSettings = true }
                    } else {
                        Button("返回对话", systemImage: "chevron.left") { fleet.request = nil }
                            .accessibilityIdentifier("backToChat")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if fleet.request != nil {
                        RequestMenu()
                    } else {
                        Button("通知", systemImage: "bell") { showNotifications = true }
                            .accessibilityIdentifier("assistantNotifications")
                        Button("新对话", systemImage: "square.and.pencil") {
                            draft = ""
                            pending = nil
                            fleet.conversation = Conversation()
                        }.disabled(busy)
                    }
                }
            }
            .task(id: "\(conversation.thread)-\(revision)-\(fleet.selection)") {
                guard fleet.selection == 0 else { return }
                await load(conversation)
            }
            .onChange(of: fleet.conversation) { old, new in
                if old.thread != new.thread {
                    messages = []
                    if !busy { pending = nil }
                }
                failure = nil
            }
            .onChange(of: fleet.request) {
                if fleet.request != nil {
                    composing = false
                    openSettings = false
                    showNotifications = false
                    choosing = false
                }
            }
            .sheet(isPresented: $openSettings) { Preferences() }
            .sheet(isPresented: $showNotifications) {
                NavigationStack {
                    NotificationSettings().toolbar { Button("关闭") { showNotifications = false } }
                }
            }
            .sheet(isPresented: $choosing) {
                NavigationStack {
                    SessionList(select: { work in
                        fleet.open(work)
                        choosing = false
                    })
                    .navigationTitle("选择会话")
                    .toolbar { Button("关闭") { choosing = false } }
                }
            }
        }
    }

    private var conversationView: some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 22) {
                    if messages.isEmpty { welcome }
                    ForEach(messages) { item in
                        MessagePair(item: item) { approve in
                            Task { await update(item, approve: approve) }
                        }
                    }
                    if let pending {
                        Text(pending.prompt).padding(14)
                            .background(.indigo.opacity(0.12), in: RoundedRectangle(cornerRadius: 16))
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                    if busy { ProgressView().frame(maxWidth: .infinity) }
                    if let failure {
                        VStack(alignment: .leading, spacing: 10) {
                            Label(failure, systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
                            if pending != nil {
                                Button("核对并重试") { Task { await send() } }.disabled(busy)
                            } else if !fleet.sessions.isEmpty {
                                Button("选择会话") { choosing = true }
                            }
                        }.font(.callout)
                    }
                    Color.clear.frame(height: 1).id("end")
                }.padding(.horizontal, 20).padding(.top, 14)
            }
            .chatCanvas($composing)
            .onChange(of: messages.last?.updated) { scroll.scrollTo("end", anchor: .bottom) }
            .onChange(of: busy) { scroll.scrollTo("end", anchor: .bottom) }
            .refreshable { await fleet.refresh(); revision += 1 }
        }
        .safeAreaInset(edge: .top, spacing: 0) { ReviewBanner { composing = false; fleet.request = $0 } }
        .safeAreaInset(edge: .bottom) {
            if !fleet.devices.isEmpty { composer }
        }
    }

    @ViewBuilder private var welcome: some View {
        if fleet.devices.isEmpty {
            VStack(alignment: .leading, spacing: 18) {
                WorkspaceMark(size: 108)
                    .padding(-17)
                Text("把工作带在身边").font(.largeTitle.bold()).fixedSize(horizontal: false, vertical: true)
                Text("先连接运行 OpenClaw 的 VPS，再添加你的电脑，就能从手机继续工作。")
                    .font(.body).foregroundStyle(.secondary).lineSpacing(4)
                VStack(spacing: 16) {
                    intro("server.rack", "连接助手", "用对话分派任务，离线后也能查看进度")
                    intro("terminal", "接续会话", "找到电脑上的项目，接着上次的工作")
                    intro("tray.and.arrow.down", "收取成果", "预览文件，保存或分享给其他人")
                }.padding(.vertical, 12)
                Button { fleet.pairing = true } label: {
                    Label("添加第一台设备", systemImage: "qrcode.viewfinder")
                        .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 8)
                }
                .buttonStyle(.borderedProminent).buttonBorderShape(.roundedRectangle(radius: 16))
                .accessibilityIdentifier("startPairing")
            }.padding(.top, 26).padding(.horizontal, 4)
        } else if let session {
            VStack(alignment: .leading, spacing: 12) {
                Label(session.session.tool, systemImage: "terminal.fill").foregroundStyle(.indigo)
                Text(session.session.project).font(.largeTitle.bold())
                Text("\(session.device.name) · \(session.session.label)")
                    .foregroundStyle(.secondary)
                Text("下一条消息会发送到这个会话。").font(.callout).foregroundStyle(.secondary)
            }.padding(.top, 30)
        } else {
            VStack(alignment: .leading, spacing: 18) {
                Label("\(fleet.online.count) 台设备在线", systemImage: "network").font(.subheadline)
                    .foregroundStyle(.indigo)
                Text("接下来做什么？").font(.largeTitle.bold())
                if fleet.host == nil {
                    Button("添加智能体主机") { fleet.pairing = true }.buttonStyle(.borderedProminent)
                }
                if let action = fleet.sessions.first(where: { $0.session.resumable && fleet.online[$0.device.id] != nil }) {
                    Button {
                        fleet.open(action)
                        composing = true
                    } label: {
                        VStack(alignment: .leading, spacing: 10) {
                            Label("继续最近的工作", systemImage: "arrow.turn.down.right")
                                .font(.subheadline.weight(.medium))
                            Text(action.session.project).font(.title2.weight(.semibold)).foregroundStyle(.primary)
                            Text(action.device.name + " · " + action.session.tool)
                                .font(.subheadline).foregroundStyle(.secondary)
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(18)
                            .background(.indigo.opacity(0.08), in: RoundedRectangle(cornerRadius: 20))
                    }
                }
                if !fleet.jobs.isEmpty {
                    Text("最近任务").font(.headline).padding(.top, 12)
                    ForEach(fleet.jobs.prefix(3)) { job in
                        Button { fleet.open(job) } label: { JobRow(job: job) }.buttonStyle(.plain)
                    }
                } else {
                    Text("告诉助手你的需求，或输入“继续刚才的工作”，自动寻找已授权的会话。")
                        .foregroundStyle(.secondary).lineSpacing(4)
                }
            }.padding(.top, 26)
        }
    }

    private func intro(_ icon: String, _ title: String, _ detail: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon).font(.title3).foregroundStyle(.indigo)
                .frame(width: 44, height: 44).background(.indigo.opacity(0.09), in: RoundedRectangle(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var composer: some View {
        VStack(spacing: 12) {
            HStack {
                Button { choosing = true } label: {
                    Label(session?.session.tool ?? target?.name ?? "选择会话", systemImage: "point.3.connected.trianglepath.dotted")
                        .lineLimit(1)
                }.disabled(busy || pending != nil)
                Spacer()
                Menu {
                    Picker("执行模式", selection: $mode) {
                        ForEach(Autonomy.allCases) { Text($0.title).tag($0) }
                    }
                } label: {
                    Label(mode.title, systemImage: "chevron.up.chevron.down")
                }
            }.font(.footnote.weight(.medium)).foregroundStyle(.secondary)
            HStack(alignment: .bottom, spacing: 12) {
                TextField(session == nil ? "给助手发消息" : "继续这个会话", text: $draft, axis: .vertical)
                    .focused($composing).lineLimit(1...6).padding(.vertical, 9)
                    .accessibilityIdentifier("prompt")
                Button { Task { await send() } } label: {
                    Image(systemName: "arrow.up.circle.fill").font(.system(size: 36))
                }
                .accessibilityLabel("发送")
                .disabled(busy || prompt.isEmpty || running || pending != nil || prompt.count > 16000)
            }.padding(.leading, 16).padding(.trailing, 8).padding(.vertical, 7)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 24))
        }.padding(.horizontal, 16).padding(.vertical, 10)
            .background { Color(.systemBackground).onTapGesture { composing = false } }
    }

    @MainActor private func load(_ thread: Conversation) async {
        guard let id = thread.deviceID, let device = fleet.devices.first(where: { $0.id == id }) else { return }
        do {
            let node = try Node(device)
            let list = try await node.jobs(thread: thread.thread)
            guard thread == conversation, !Task.isCancelled else { return }
            messages = Array(list.reversed())
            while let last = messages.last, last.active, !Task.isCancelled {
                try await Task.sleep(for: .seconds(last.state == "waiting" ? 4 : 1.3))
                let status = try await node.job(last.id)
                guard thread == conversation, messages.last?.id == status.id, !Task.isCancelled else { return }
                if status != last {
                    messages[messages.count - 1] = status
                    fleet.record(status, on: device)
                }
            }
        } catch {
            if !Task.isCancelled && thread == conversation { failure = WorkFailure.describe(error) }
        }
    }

    @MainActor private func send() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        failure = nil
        composing = false
        do {
            let device: Device
            let submission: Submission
            if let pending, let target {
                device = target
                submission = pending
            } else {
                let text = prompt
                guard !text.isEmpty else { return }
                let prior = conversation
                let route = try await fleet.route(text, from: prior)
                guard prior == conversation else { return }
                device = route.0
                fleet.conversation = route.1
                let automatic = [automaticChat ? "chat" : nil, automaticResume ? "resume" : nil].compactMap { $0 }
                submission = Submission(thread: route.1.thread, prompt: text, ref: route.1.ref, mode: mode, automatic: automatic)
                pending = submission
                if text == prompt { draft = "" }
            }
            let item = try await Node(device).submit(submission)
            fleet.record(item, on: device)
            pending = nil
            revision += 1
        } catch {
            if case NodeError.response(let status, _) = error, (400..<500).contains(status) {
                if draft.isEmpty { draft = pending?.prompt ?? "" }
                pending = nil
            }
            failure = WorkFailure.describe(error)
        }
    }

    @MainActor private func update(_ item: WorkItem, approve: Bool) async {
        guard let target, !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let updated = try await Node(target).update(item.id, approve: approve)
            fleet.record(updated, on: target)
            revision += 1
        } catch { failure = WorkFailure.describe(error) }
    }
}

extension View {
    // Scope the tap to the conversation, leaving the composer and its controls outside it.
    func chatCanvas(_ focus: FocusState<Bool>.Binding) -> some View {
        frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .onTapGesture { focus.wrappedValue = false }
            .scrollDismissesKeyboard(.interactively)
    }
}

struct MessagePair: View {
    let item: WorkItem
    let update: (Bool) -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(item.prompt).textSelection(.enabled).padding(14)
                .background(.indigo.opacity(0.12), in: RoundedRectangle(cornerRadius: 18))
                .frame(maxWidth: .infinity, alignment: .trailing)
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label(item.title, systemImage: item.icon).foregroundStyle(item.tint)
                    Spacer()
                    Text(item.summary).foregroundStyle(.secondary)
                }.font(.caption.weight(.medium))
                if let reply = item.result { Text(reply).textSelection(.enabled).lineSpacing(4) }
                if let error = item.error { Text(WorkFailure(code: error).localizedDescription).foregroundStyle(.secondary) }
                if item.active {
                    HStack {
                        if item.state == "waiting" {
                            Button("确认执行") { update(true) }.buttonStyle(.borderedProminent)
                        } else { ProgressView() }
                        Button("取消任务", role: .destructive) { update(false) }.buttonStyle(.bordered)
                    }
                }
            }
        }
    }
}
