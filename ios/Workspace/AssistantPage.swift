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
    @Environment(\.scenePhase) private var phase
    @State private var draft = ""
    @State private var openSettings = false
    @State private var searching = false
    @State private var showNotifications = false
    @State private var choosing = false
    @State private var reading: LocatedSession?
    @State private var planHost: Device?
    @State private var waitOffer: SessionWait?
    @State private var waitReview: PlanLaunch?
    @State private var busy = false
    @State private var failure: String?
    @State private var reconnecting = false
    @State private var readFailure: String?
    @State private var messages: [WorkItem] = []
    @State private var pending: PendingTurn?
    @State private var askNext = false
    @State private var sending = false
    @State private var editingName = false
    @State private var showingIntro = false
    @AppStorage(AssistantIdentity.key) private var savedName = ""
    private var assistantName: String { AssistantIdentity.validName(savedName) ?? AssistantIdentity.original }
    @State private var revision = 0
    @FocusState private var composing: Bool
    @AppStorage("mode") private var mode: Autonomy = .autonomous
    @AppStorage("automaticChat") private var automaticChat = true
    @AppStorage("automaticResume") private var automaticResume = false
    @AppStorage("workspace.collectTaskFiles") private var collectTaskFiles = true

    private var conversation: Conversation { fleet.conversation }
    private var target: Device? { fleet.devices.first { $0.id == conversation.deviceID } ?? fleet.host }
    private var session: LocatedSession? {
        fleet.sessions.first { $0.device.id == conversation.deviceID && $0.id == conversation.ref }
    }
    private var prompt: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private struct Observation: Equatable {
        let thread: Conversation
        let revision: Int
        let active: Bool
    }
    private var observation: Observation {
        Observation(thread: conversation, revision: revision,
                    active: fleet.selection == 0 && phase == .active && fleet.request == nil)
    }
    private var running: Bool { messages.last?.active == true }
    private var stoppable: WorkItem? {
        guard let last = messages.last, last.thread == conversation.thread,
              last.state == "running" || last.state == "queued" else { return nil }
        return last
    }

    var body: some View {
        NavigationStack {
            Group {
                if let request = fleet.request {
                    AssistantRequestPanel(route: request).id(request)
                } else {
                    conversationView
                }
            }
            .navigationTitle(assistantName).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Button { composing = false; editingName = true } label: {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 4) {
                                WorkspaceMark(size: 30).accessibilityHidden(true)
                                Text(assistantName)
                                Image(systemName: "chevron.down").font(.caption2.bold()).foregroundStyle(.secondary)
                            }
                            Text(assistantName)
                            WorkspaceMark(size: 30)
                        }.font(.headline).lineLimit(1)
                            .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                        .accessibilityLabel("修改助手名字，" + assistantName)
                        .accessibilityIdentifier("renameAssistant")
                        .disabled(fleet.request != nil)
                }
                ToolbarItem(placement: .topBarLeading) {
                    if fleet.request == nil {
                        Button("个人设置", systemImage: "slider.horizontal.3") { openSettings = true }
                            .disabled(sending)
                    } else {
                        Button("返回对话", systemImage: "chevron.left") { fleet.request = nil }
                            .accessibilityIdentifier("backToChat")
                    }
                }
                if fleet.request != nil {
                    ToolbarItem(placement: .topBarTrailing) {
                        RequestMenu()
                    }
                } else {
                    if !fleet.devices.isEmpty {
                        ToolbarItem(placement: .topBarLeading) {
                            Button("搜索全部", systemImage: "magnifyingglass") {
                                composing = false
                                searching = true
                            }.accessibilityIdentifier("globalSearch")
                        }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("通知", systemImage: "bell") { showNotifications = true }
                            .accessibilityIdentifier("assistantNotifications")
                    }
                    if !fleet.devices.isEmpty {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("新对话", systemImage: "square.and.pencil") {
                                draft = ""
                                askNext = false
                                pending = nil
                                fleet.conversation = Conversation()
                            }.disabled(busy)
                        }
                    }
                }
            }
            .task(id: observation) {
                guard observation.active, !Task.isCancelled else { return }
                await load(observation)
            }
            .onChange(of: fleet.conversation) { old, new in
                waitOffer = nil
                readFailure = nil
                reconnecting = false
                if old.thread != new.thread || old.deviceID != nil && old.deviceID != new.deviceID {
                    messages = []
                    if let pending, pending.submission.thread != new.thread ||
                        !fleet.devices.contains(where: { $0.id == new.deviceID && $0.client == pending.client }) {
                        self.pending = nil
                    }
                }
                failure = nil
            }
            .onChange(of: draft) {
                if let offer = waitOffer, offer.text != prompt {
                    waitOffer = nil
                    failure = nil
                }
            }
            .onChange(of: fleet.request) {
                if fleet.request != nil {
                    reading = nil
                    composing = false
                    editingName = false
                    searching = false
                    showingIntro = false
                    openSettings = false
                    showNotifications = false
                    choosing = false
                }
            }
            .sheet(isPresented: $editingName) { AssistantNameEditor() }
            .sheet(isPresented: $searching) { SearchSheet() }
            .sheet(isPresented: $showingIntro) { LinkIntroduction() }
            .sheet(isPresented: $openSettings) { Preferences() }
            .sheet(item: $planHost) { host in
                PlanEditor(host: host, prompt: prompt, askAll: askNext) { started in
                    if started { askNext = false }
                }
            }
            .sheet(item: $waitReview) { plan in
                PlanReview(plan: plan, stillAllowed: { canSubmitWait(plan) }) { result in
                    waitReview = nil
                    let uncertain: Bool
                    if case .uncertain = result { uncertain = true } else { uncertain = false }
                    if let offer = waitOffer, offer.text == prompt, offer.origin == conversation {
                        if !uncertain { draft = ""; askNext = false }
                        failure = nil
                        waitOffer = nil
                    }
                    fleet.showPlan(on: plan.host, id: plan.id, uncertain: uncertain)
                }
            }
            .sheet(isPresented: $showNotifications) {
                NavigationStack {
                    NotificationSettings().toolbar { Button("关闭") { showNotifications = false } }
                }
            }
            .sheet(item: $reading) { SessionRepliesPage(source: $0) }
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
                    if messages.isEmpty && pending == nil && !sending && !reconnecting && readFailure == nil { welcome }
                    ForEach(messages) { item in
                        MessagePair(item: item, device: target,
                                    canRegenerate: !busy && pending == nil && !running,
                                    regenerate: { Task { await send(again: item) } },
                                    update: { approve in Task { await update(item, approve: approve) } })
                    }
                    if let pending, pending.submission.thread == conversation.thread,
                       !messages.contains(where: { $0.id == pending.submission.id }) {
                        PromptBubble(text: pending.submission.prompt)
                    }
                    if sending && !running { ThinkingLine(title: "发送中") }
                    if let offer = waitOffer, let live = liveTarget(for: offer) {
                        VStack(alignment: .leading, spacing: 10) {
                            Label(live.name, systemImage: "hourglass").font(.headline)
                                .accessibilityIdentifier("waitTarget")
                            Text(live.subtitle).font(.caption).foregroundStyle(.secondary)
                            Text(live.available ? "原会话已空闲" :
                                 "等待原会话空闲，最多 6 小时。")
                            Button("核对接续任务", systemImage: "clock.arrow.circlepath") {
                                composing = false
                                do {
                                    waitReview = try offer.launch(live, policy: waitPolicy(live),
                                                                  collecting: collectTaskFiles)
                                } catch {
                                    waitOffer = nil
                                    failure = WorkFailure.describe(error)
                                }
                            }.buttonStyle(.borderedProminent).disabled(busy || running || waitReview != nil)
                                .accessibilityIdentifier("reviewSessionWait")
                        }.font(.callout)
                    } else if let failure {
                        VStack(alignment: .leading, spacing: 10) {
                            Label(failure, systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
                            if pending != nil {
                                Button("核对并重试") { Task { await send() } }.disabled(busy)
                            } else if !fleet.sessions.isEmpty {
                                Button("选择会话") { choosing = true }
                            }
                        }.font(.callout)
                    } else if let readFailure {
                        VStack(alignment: .leading, spacing: 10) {
                            Label(readFailure, systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
                            Button("重新读取对话") { revision += 1 }
                        }.font(.callout)
                    }
                    Color.clear.frame(height: 1).id("end")
                }.padding(.horizontal, 20).padding(.top, 14)
                    .chatMargins($composing, width: 20)
            }
            .chatCanvas($composing)
            .onChange(of: messages.last?.updated) { scroll.scrollTo("end") }
            .onChange(of: busy) { scroll.scrollTo("end") }
            .onChange(of: waitOffer?.target.id) { scroll.scrollTo("end") }
            .refreshable { await fleet.refresh(); revision += 1 }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                ReviewBanner { composing = false; fleet.request = $0 }
                if savedName.isEmpty && !messages.isEmpty && !running && !busy && fleet.requests.isEmpty {
                    Button {
                        composing = false
                        showingIntro = true
                    } label: {
                        HStack {
                            Label("认识 Link", systemImage: "person.crop.circle")
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption2.bold()).foregroundStyle(.secondary)
                        }
                        .font(.subheadline).padding(.horizontal, 14).frame(minHeight: 44)
                        .background(.indigo.opacity(0.08), in: .rect(cornerRadius: 14))
                    }.buttonStyle(.plain).padding(.horizontal, 16)
                        .accessibilityIdentifier("meetLink")
                }
            }.background(.background)
        }
        .safeAreaInset(edge: .bottom) {
            if !fleet.devices.isEmpty { composer }
        }
    }

    @ViewBuilder private var welcome: some View {
        if fleet.devices.isEmpty {
            LinkWelcome(savedName: savedName, paired: !fleet.devices.isEmpty,
                        rename: { composing = false; editingName = true },
                        pair: { fleet.pairing = true })
        } else if let session {
            VStack(alignment: .leading, spacing: 12) {
                Label(session.session.tool, systemImage: "terminal.fill").foregroundStyle(.indigo)
                Text(session.session.project).font(.largeTitle.bold())
                let note = fleet.sessionMarks[session].note
                if !note.isEmpty { Label(note, systemImage: "note.text").font(.subheadline) }
                Text("\(session.device.name) · \(session.session.label) · \(session.id.prefix(6))")
                    .foregroundStyle(.secondary)
            }.padding(.top, 24)
        } else {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("\(AssistantIdentity.greeting())，我是 \(assistantName)")
                        .font(.largeTitle.bold()).accessibilityIdentifier("firstGreeting")
                    HStack(spacing: 6) {
                        Circle().fill(fleet.online.isEmpty ? Color.secondary : .green)
                            .frame(width: 7, height: 7).accessibilityHidden(true)
                        Text("\(fleet.online.count) 台设备在线").monospacedDigit()
                    }.font(.subheadline).foregroundStyle(.secondary)
                }
                if fleet.host == nil {
                    if fleet.hosts.isEmpty {
                        Button("添加智能体主机") { fleet.pairing = true }.buttonStyle(.borderedProminent)
                    } else {
                        Button("选择默认主机") { openSettings = true }.buttonStyle(.borderedProminent)
                    }
                }
                if let action = fleet.recentHandoff {
                    Button {
                        guard let latest = fleet.recentHandoff, latest.id == action.id,
                              latest.device.client == action.device.client, latest.session == action.session else {
                            failure = WorkFailure(code: "session_changed").localizedDescription
                            return
                        }
                        fleet.open(latest)
                        composing = true
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "arrow.turn.down.right")
                                .font(.title3.weight(.semibold)).foregroundStyle(.tint)
                                .frame(width: 40, height: 40)
                                .background(.background, in: .circle)
                            VStack(alignment: .leading, spacing: 5) {
                                Text("继续 · " + action.session.project)
                                    .font(.headline).foregroundStyle(.primary).lineLimit(2)
                                Text(action.device.name + " · " + action.session.tool)
                                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.secondary)
                        }.padding(16)
                            .background(.tint.opacity(0.075), in: .rect(cornerRadius: 20))
                    }.buttonStyle(.plain).accessibilityIdentifier("recentHandoff")
                }
                if !fleet.jobs.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("最近任务").font(.headline)
                            Spacer()
                            Button("全部") {
                                fleet.activityTab = 0
                                fleet.selection = 3
                            }.font(.subheadline).frame(minHeight: 44)
                        }
                        ForEach(fleet.jobs.prefix(3)) { job in
                            if job.id != fleet.jobs.first?.id { Divider() }
                            Button { fleet.open(job) } label: { JobRow(job: job) }.buttonStyle(.plain)
                        }
                    }
                }
            }.padding(.top, 26)
        }
    }

    private var composer: some View {
        VStack(spacing: 4) {
            if conversation.ref == nil, let id = conversation.deviceID, let target,
               let host = fleet.host, id != host.id {
                Text("当前 · \(target.name)　新对话 · \(host.name)")
                    .font(.footnote).foregroundStyle(.secondary)
                    .accessibilityIdentifier("originalChatHost")
            }
            if reconnecting {
                Label("正在重连…", systemImage: "arrow.triangle.2.circlepath")
                    .font(.footnote).foregroundStyle(.secondary)
                    .accessibilityIdentifier("conversationReconnecting")
            }
            if !running, !reconnecting, let session, session.session.state == "busy",
               let step = fleet.recentSteps(for: session).last {
                Label(step.label, systemImage: step.symbol)
                    .font(.footnote).foregroundStyle(.secondary)
                    .accessibilityIdentifier("selectedSessionStep")
            }
            HStack {
                Button { choosing = true } label: {
                    Label(session.map { "\($0.device.name) · \($0.session.project) · \($0.session.tool)" }
                          ?? target?.name ?? "选择会话", systemImage: "point.3.connected.trianglepath.dotted")
                        .lineLimit(1)
                        .truncationMode(.middle)
                }.disabled(busy || pending != nil)
                Spacer()
                if let session, SessionReplies.allowed(on: session.device) {
                    Button {
                        composing = false
                        reading = session
                    } label: {
                        Image(systemName: "text.bubble").frame(minWidth: 44, minHeight: 44)
                    }
                    .disabled(fleet.online[session.device.id] == nil)
                    .accessibilityLabel("查看原会话最近回复")
                    .accessibilityIdentifier("readOriginalSession")
                }
                Menu {
                    if let host = fleet.coordinator {
                        Button("安排多 Agent 协作", systemImage: "arrow.triangle.branch") {
                            composing = false
                            planHost = host
                        }.disabled(busy || pending != nil).accessibilityIdentifier("composePlan")
                    }
                    Picker("执行模式", selection: $mode) {
                        ForEach(Autonomy.allCases) { Text($0.title).tag($0) }
                    }
                    if mode != .assisted {
                        Toggle("仅下一条先确认", systemImage: "hand.raised", isOn: $askNext)
                            .disabled(pending != nil || busy)
                    }
                    if fleet.devices.contains(where: { fleet.supportsTaskFiles(on: $0) }) {
                        Section("接续已授权的电脑会话时") {
                            Toggle("接收任务成品", systemImage: "tray.and.arrow.down", isOn: $collectTaskFiles)
                        }
                    }
                } label: {
                    Label(askNext && mode != .assisted ? "下一条先确认" : mode.title,
                          systemImage: "chevron.up.chevron.down")
                }.accessibilityIdentifier("executionMode")
                    .onChange(of: mode) { askNext = false }
            }.font(.footnote.weight(.medium)).foregroundStyle(.secondary)
                .frame(minHeight: 44).padding(.horizontal, 4)
            HStack(alignment: .bottom, spacing: 4) {
                TextField(session == nil ? "给 \(assistantName) 发消息" : "继续这个会话", text: $draft, axis: .vertical)
                    .focused($composing).lineLimit(1...6).padding(.vertical, 9)
                    .accessibilityIdentifier("prompt")
                VoiceButton(draft: $draft, enabled: !busy && !running && pending == nil) {
                    composing = false
                }.id(conversation)
                let active = stoppable
                let canSend = !prompt.isEmpty && !running && pending == nil && prompt.unicodeScalars.count <= VoiceDraft.limit
                ComposerAction(stopping: active != nil, enabled: !busy && (active != nil || canSend)) {
                    if let active {
                        Task { await update(active, approve: false) }
                    } else {
                        Task { await send() }
                    }
                }
            }.padding(.leading, 16).padding(.trailing, 8).padding(.vertical, 7)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 24))
        }.padding(.horizontal, 16).padding(.bottom, 8)
            .background { Color(.systemBackground).onTapGesture { composing = false } }
    }

    @MainActor private func load(_ expected: Observation) async {
        let thread = expected.thread
        reconnecting = false
        readFailure = nil
        guard let id = thread.deviceID, let device = fleet.devices.first(where: { $0.id == id }) else { return }
        func current() -> Bool {
            observation == expected && fleet.devices.contains {
                $0.id == id && $0.client == device.client && thread.canRead(with: $0.grants)
            }
        }
        do {
            let node = try Node(device)
            let list = try await ReadRecovery.recover(current: current, reconnecting: { reconnecting = $0 }) {
                try await node.jobs(thread: thread.thread)
            }
            guard list.allSatisfy({ $0.thread == thread.thread }) else { throw NodeError.reply }
            if let latest = list.first, latest.publishedFiles,
               latest.id == messages.last?.id, messages.last?.active == true {
                fleet.record(latest, on: device)
            }
            messages = Array(list.reversed())
            if let pending, list.contains(where: { $0.id == pending.submission.id }) {
                self.pending = nil
                failure = nil
            }
            while let last = messages.last, last.active, !Task.isCancelled {
                try await Task.sleep(for: .seconds(last.state == "waiting" ? 4 : 1.3))
                let status = try await ReadRecovery.recover(current: current, reconnecting: { reconnecting = $0 }) {
                    try await node.job(last.id)
                }
                guard messages.last == last else { return }
                guard status.id == last.id, status.thread == thread.thread else { throw NodeError.reply }
                if status != last {
                    messages[messages.count - 1] = status
                    fleet.record(status, on: device)
                }
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled && current() else { return }
            reconnecting = false
            switch error {
            case NodeError.unauthorized, NodeError.forbidden, NodeError.identity: messages = []
            default: break
            }
            readFailure = WorkFailure.describe(error)
        }
    }

    private func waitPolicy(_ target: PlanTarget) -> ApprovalPlan {
        fleet.approval(for: target.device, action: "resume", project: target.project, mode: mode,
                       askOnce: askNext, fallback: automaticResume)
    }

    private func liveTarget(for offer: SessionWait) -> PlanTarget? {
        guard let host = fleet.coordinator else { return nil }
        return offer.current(host: host, targets: fleet.planTargets(on: host), conversation: conversation, text: prompt)
    }

    private func canSubmitWait(_ plan: PlanLaunch) -> Bool {
        guard !busy, !running, pending == nil, fleet.request == nil, let offer = waitOffer,
              let live = liveTarget(for: offer) else { return false }
        return offer.permits(plan, on: live, policy: waitPolicy(live), collecting: collectTaskFiles)
    }

    @MainActor private func send(again original: WorkItem? = nil) async {
        guard !busy, !running else { return }
        let prior = conversation
        busy = true
        sending = true
        defer { busy = false; sending = false }
        failure = nil
        waitOffer = nil
        composing = false
        var context = prior
        do {
            let turn: PendingTurn
            if let original {
                guard pending == nil, let target, target.id == prior.deviceID,
                      messages.contains(original) else { return }
                let plan = fleet.approval(for: target, action: original.action, project: original.project,
                                          mode: mode, askOnce: askNext, fallback: automaticChat)
                guard var submission = original.regenerate(in: prior, mode: plan.mode,
                                                            automaticChat: plan.automatic.contains("chat"))
                else { return }
                submission.collect = submission.collect && collectTaskFiles && fleet.supportsTaskFiles(on: target)
                turn = PendingTurn(submission: submission, client: target.client, regeneration: true)
            } else if let pending {
                guard let target, target.client == pending.client else { throw WorkFailure(code: "device_missing") }
                let before = pending.submission
                let plan = fleet.approval(for: target, action: before.ref == nil ? "chat" : "resume",
                    project: before.project, mode: mode, askOnce: askNext,
                    fallback: before.ref == nil ? automaticChat : automaticResume)
                let safe = before.restrictedForRetry(plan, stillCollecting: collectTaskFiles && fleet.supportsTaskFiles(on: target))
                if safe.mode != before.mode || safe.collect != before.collect {
                    // A submitted turn may have completed even if its network reply was lost.
                    do {
                        let item = try await Node(target).job(before.id)
                        guard item.thread == before.thread, item.id == before.id else { throw NodeError.reply }
                        fleet.record(item, on: target)
                        guard conversation == prior else { return }
                        self.pending = nil
                        askNext = false
                        revision += 1
                        return
                    } catch NodeError.response(404, "task_not_found") { /* retry below with the same UUID */ }
                }
                guard conversation == prior else { return }
                turn = PendingTurn(submission: safe, client: pending.client, regeneration: pending.regeneration)
            } else {
                let text = prompt
                guard !text.isEmpty else { return }
                let route = try await fleet.route(text, from: prior)
                guard prior == conversation, text == prompt else { return }
                let device: Device
                let next: Conversation
                let planned: AgentSession?
                switch route {
                case .busy(let match):
                    failure = WorkFailure(code: "session_busy").localizedDescription
                    if let host = fleet.coordinator {
                        let policy = fleet.approval(for: match.device, action: "resume", project: match.session.project,
                                                    mode: mode, askOnce: askNext, fallback: automaticResume)
                        waitOffer = SessionWait(host: host, targets: fleet.planTargets(on: host), session: match,
                                                origin: prior, text: text, policy: policy, collect: collectTaskFiles)
                    }
                    return
                case .send(let destination, let thread, let session):
                    device = destination
                    next = thread
                    planned = session
                }
                guard let current = fleet.devices.first(where: {
                    $0.client == device.client && $0.id == next.deviceID && $0.address == device.address
                }), next.canRead(with: current.grants) else {
                    throw WorkFailure(code: "device_missing")
                }
                var project: String?
                var sessionUpdated: Double?
                if let ref = next.ref {
                    guard let entry = fleet.catalogs[current.id]?.sessions.first(where: { $0.ref == ref }),
                          entry == planned, next.canRead(with: current.grants), fleet.online[current.id] != nil else {
                        throw WorkFailure(code: "session_changed")
                    }
                    project = entry.project
                    if fleet.online[current.id]?.sessionVersionCheck == true { sessionUpdated = entry.updated }
                }
                let plan = fleet.approval(for: current, action: next.ref == nil ? "chat" : "resume",
                    project: project, mode: mode, askOnce: askNext,
                    fallback: next.ref == nil ? automaticChat : automaticResume)
                context = next
                fleet.conversation = next
                let submission = Submission(thread: next.thread, prompt: text, ref: next.ref,
                                            mode: plan.mode, automatic: plan.automatic, project: project,
                                            collect: next.ref != nil && collectTaskFiles && fleet.supportsTaskFiles(on: device),
                                            sessionUpdated: sessionUpdated)
                turn = PendingTurn(submission: submission, client: device.client, regeneration: false)
                if text == prompt { draft = "" }
            }
            pending = turn
            guard let device = fleet.devices.first(where: { $0.client == turn.client && $0.id == context.deviceID }),
                  context == conversation, context.canRead(with: device.grants),
                  context.thread == turn.submission.thread, context.ref == turn.submission.ref
            else { throw WorkFailure(code: "device_missing") }
            let item = try await Node(device).submit(turn.submission)
            guard item.thread == context.thread, item.id == turn.submission.id else { throw NodeError.reply }
            fleet.record(item, on: device)
            guard context == conversation else { return }
            if savedName.isEmpty { savedName = AssistantIdentity.original }
            if !messages.contains(where: { $0.id == item.id }) { messages.append(item) }
            pending = nil
            askNext = false
            revision += 1
        } catch {
            guard context == conversation else { return }
            if case NodeError.response(let status, _) = error, (400..<500).contains(status) {
                if draft.isEmpty, let pending, !pending.regeneration { draft = pending.submission.prompt }
                pending = nil
            }
            failure = WorkFailure.describe(error)
        }
    }

    @MainActor private func update(_ item: WorkItem, approve: Bool) async {
        let context = conversation
        guard let target, target.id == context.deviceID, item.thread == context.thread,
              let latest = messages.last, latest.matches(item), latest.active,
              !busy, observation.active else { return }
        busy = true
        defer { busy = false }
        let job = LocatedJob(device: target, item: latest)
        let control: JobControl = approve ? .approve : item.state == "waiting" ? .decline : .cancel
        let updated = await fleet.send(control, for: job)
        guard context == conversation, messages.last?.id == item.id else { return }
        failure = nil
        if let updated, let last = messages.last, updated.canFollow(last) {
            messages[messages.count - 1] = updated
        } else if fleet.request == nil, fleet.selection == 0 {
            fleet.request = job.requestRoute
        }
        revision += 1
    }
}

extension View {
    // iOS expands nearby buttons into otherwise empty padding. Give the two margins
    // their own tap targets within the scroll view while the keyboard is visible.
    func chatMargins(_ focus: FocusState<Bool>.Binding, width: CGFloat) -> some View {
        overlay {
            if focus.wrappedValue {
                let margin = Color.clear.frame(width: width)
                    .contentShape(Rectangle())
                    .onTapGesture { focus.wrappedValue = false }
                HStack(spacing: 0) {
                    margin
                    Spacer(minLength: 0)
                    margin
                }.accessibilityHidden(true)
            }
        }
    }

    // Scope the tap to the conversation, leaving the composer and its controls outside it.
    func chatCanvas(_ focus: FocusState<Bool>.Binding) -> some View {
        frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .onTapGesture { focus.wrappedValue = false }
            .scrollDismissesKeyboard(.interactively)
    }
}

struct PromptBubble: View {
    let text: String
    var body: some View {
        Text(verbatim: text).textSelection(.enabled).padding(14)
            .background(.indigo.opacity(0.12), in: RoundedRectangle(cornerRadius: 18))
            .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

struct MessagePair: View {
    let item: WorkItem
    let device: Device?
    let canRegenerate: Bool
    let regenerate: () -> Void
    let update: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            PromptBubble(text: item.prompt)
            VStack(alignment: .leading, spacing: 4) {
                TaskTimeline(item: item, device: device?.name ?? "")
                if let reply = item.result, !reply.isEmpty {
                    Text(verbatim: reply).textSelection(.enabled).lineSpacing(4)
                        .accessibilityIdentifier("replyText")
                }
                if item.state == "completed" {
                    if let device {
                        TaskDeliveries(item: item, device: device)
                    }
                    ReplyFooter(reply: item.result ?? "", summary: item.summary,
                                job: device.map { LocatedJob(device: $0, item: item) },
                                canRegenerate: canRegenerate, regenerate: regenerate)
                }
                if let error = item.error {
                    Text(WorkFailure(code: error).localizedDescription).foregroundStyle(.secondary)
                }
                if item.state == "waiting" {
                    if item.output == "requested" { DeliveryConsent() }
                    HStack {
                        Button("确认执行") { update(true) }.buttonStyle(.borderedProminent)
                        Button("取消任务", role: .destructive) { update(false) }.buttonStyle(.bordered)
                    }
                }
            }
        }
    }
}
