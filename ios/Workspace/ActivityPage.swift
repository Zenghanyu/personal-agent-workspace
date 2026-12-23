import SwiftUI

struct JobRow: View {
    let job: LocatedJob
    var body: some View {
        let item = job.item
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: item.icon).font(.title3).foregroundStyle(item.tint)
                .frame(width: 26, height: 24)
            VStack(alignment: .leading, spacing: 6) {
                Text(item.prompt).font(.body.weight(.medium)).lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack {
                    Text("\(job.device.name) · \(item.title)").lineLimit(1)
                    Spacer()
                    Text(Date(timeIntervalSince1970: item.updated), style: .relative)
                }.font(.caption).foregroundStyle(.secondary)
            }
        }.contentShape(Rectangle()).padding(.vertical, 5)
    }
}

struct ProjectSessions {
    let device: Device
    let project: String

    func matches(_ other: Device) -> Bool {
        other.id == device.id && other.client == device.client && other.address == device.address
    }

    func includes(_ work: LocatedSession) -> Bool {
        matches(work.device) && work.device.grants.contains("sessions") && work.session.project == project
    }
}

struct ProjectSummary: Identifiable {
    let id: String
    let count: Int?
    let busy: Int
    private let newest: Double

    static func list(_ projects: [String], catalog: SessionCatalog?) -> [Self] {
        let groups = catalog.map { Dictionary(grouping: $0.sessions, by: \.project) }
        return projects.map { name in
            let rows = groups?[name] ?? []
            return ProjectSummary(id: name, count: groups == nil ? nil : rows.count,
                                  busy: rows.filter { $0.state == "busy" }.count,
                                  newest: rows.map(\.updated).max() ?? 0)
        }.sorted { a, b in
            if (a.busy > 0) != (b.busy > 0) { return a.busy > 0 }
            if a.newest != b.newest { return a.newest > b.newest }
            return a.id < b.id
        }
    }
}

private extension LocatedSession {
    // References are local to a device. Never recycle a row across two pairings.
    var rowKey: String { device.client + "." + session.ref }
    var statusLabel: String {
        session.state == "idle" && !canResume ? "只读" : session.label
    }
}

struct SessionProgress: View {
    let steps: [SessionStep]
    @State private var expanded = false

    var body: some View {
        if let latest = steps.last {
            VStack(alignment: .leading, spacing: 9) {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() }
                } label: {
                    HStack(spacing: 8) {
                        Label("最近 · " + latest.label, systemImage: latest.symbol)
                        Spacer()
                        Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption2.bold())
                    }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(latest == .failed ? Color.orange : .indigo)
                    .padding(.horizontal, 11).frame(minHeight: 40)
                    .background(Color.indigo.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
                .accessibilityValue(expanded ? "已展开" : "已收起")
                .accessibilityIdentifier("recentSessionStep")
                if expanded {
                    ForEach(steps.indices, id: \.self) { index in
                        HStack(spacing: 12) {
                            Image(systemName: steps[index].symbol)
                                .foregroundStyle(.indigo).frame(width: 18)
                            Text(steps[index].label)
                        }
                        .font(.subheadline)
                        .padding(.leading, 11)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("sessionStep\(index)")
                    }
                    Text("按记录顺序显示，最多 5 步。任务是否成功，请核对最终答复和成品。")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.bottom, 4)
        }
    }
}

struct SessionList: View {
    @EnvironmentObject private var fleet: Fleet
    var scope: ProjectSessions? = nil
    let select: (LocatedSession) -> Void
    @State private var search = ""
    @State private var reading: LocatedSession?
    @State private var editing: LocatedSession?
    @State private var note = ""
    @State private var showNote = false

    private var scopedDevice: Device? {
        guard let scope else { return nil }
        return fleet.devices.first(where: scope.matches)
    }

    private var available: Bool {
        guard let scope else { return true }
        guard let current = scopedDevice, current.grants.contains("sessions"),
              let status = fleet.online[current.id], status.grants.contains("sessions")
        else { return false }
        return status.projects.contains(scope.project)
    }

    private var sessions: [LocatedSession] {
        guard available else { return [] }
        let rows = fleet.sessions.filter { scope?.includes($0) ?? true }
        return fleet.sessionMarks.rows(rows, matching: search)
    }

    private func choose(_ work: LocatedSession) {
        guard available, fleet.online[work.device.id] != nil,
              let current = sessions.first(where: { $0.matchesSource(work) }),
              current.canResume else { return }
        select(current)
    }

    var body: some View {
        let visible = sessions
        List {
            if let scope {
                Section {
                    Label(scope.device.name, systemImage: scope.device.icon)
                    if let device = scopedDevice, fleet.online[device.id] == nil {
                        DeviceReconnect(device: device)
                    } else if !available {
                        Text("项目或配对权限已变化，请返回设备详情核对。").foregroundStyle(.secondary)
                    } else if visible.isEmpty {
                        if !search.isEmpty {
                            Text("本项目没有匹配的会话。").foregroundStyle(.secondary)
                        } else if fleet.catalogs[scope.device.id] == nil {
                            Text("尚未读到会话列表，下拉可重试。").foregroundStyle(.secondary)
                        } else {
                            Text("这个项目暂时没有发现会话。").foregroundStyle(.secondary)
                        }
                    }
                }
            }
            if !visible.isEmpty {
                Section {
                    ForEach(visible, id: \.rowKey) { work in
                        let connected = fleet.online[work.device.id] != nil
                        VStack(alignment: .leading, spacing: 6) {
                            sessionRow(work, connected: connected)
                            if connected {
                                let steps = fleet.recentSteps(for: work)
                                if !steps.isEmpty && (steps.count > 1 || steps.last != .end) {
                                    SessionProgress(steps: steps)
                                }
                            }
                        }
                    }
                } footer: {
                    Text("仅显示已授权项目。电脑上的会话结束当前操作后，手机才可接续。")
                }
            }
            ForEach(scope == nil ? fleet.devices : []) { device in
                if let catalog = fleet.catalogs[device.id], search.isEmpty {
                    Section(device.name) {
                        ForEach(catalog.tools) { tool in
                            LabeledContent(tool.name, value: tool.installed ? "\(tool.count) 个会话" : "命令不可用")
                                .font(.subheadline)
                        }
                    }
                }
            }
        }
        .overlay {
            if scope == nil && fleet.catalogs.isEmpty {
                ContentUnavailableView("未发现已授权会话", systemImage: "terminal",
                                       description: Text("检查工作电脑是否在线，并在设备端配置项目目录。"))
            } else if scope == nil && !search.isEmpty && visible.isEmpty {
                ContentUnavailableView.search(text: search)
            }
        }
        .searchable(text: $search, prompt: scope == nil ? "项目、工具、设备或备注" : "在此项目中搜索")
        .onChange(of: fleet.request) {
            if fleet.request != nil { reading = nil; clearNote() }
        }
        .onChange(of: editing.map { fleet.canMark($0) && available }) {
            if let editing, !available || !fleet.canMark(editing) { clearNote() }
        }
        .alert("会话备注", isPresented: $showNote, presenting: editing) { work in
            TextField("最多 24 个字", text: $note)
                .accessibilityIdentifier("sessionNoteField")
                .autocorrectionDisabled().textInputAutocapitalization(.never)
            Button("取消", role: .cancel) { clearNote() }
            Button("保存") {
                if let clean = SessionMark.clean(note) {
                    fleet.updateMark(work) { $0.note = clean }
                }
                clearNote()
            }.disabled(SessionMark.clean(note) == nil)
        } message: { work in
            Text("\(work.device.name) · \(work.session.project) · \(work.session.tool) · \(work.id.prefix(6))\n仅保存在这部 iPhone。留空可删除备注。")
        }
        .sheet(item: $reading) { source in
            SessionRepliesPage(source: source) { ready in
                reading = nil
                choose(ready)
            }
        }
        .refreshable {
            if scope == nil { await fleet.refresh() }
            else if let current = scopedDevice { await fleet.refresh(current, waitForFiles: false) }
        }
    }

    private func clearNote() {
        showNote = false
        editing = nil
        note = ""
    }

    private func sessionRow(_ work: LocatedSession, connected: Bool) -> some View {
        let item = work.session
        let canOpen = work.canResume && connected
        let mark = fleet.sessionMarks[work]
        let summary = VStack(alignment: .leading, spacing: 7) {
            HStack {
                if mark.pinned {
                    Image(systemName: "pin.fill").font(.caption).foregroundStyle(.indigo)
                        .accessibilityLabel("已置顶")
                }
                Text(item.project).font(.headline).foregroundStyle(.primary)
                Spacer()
                Text(connected ? work.statusLabel : "设备离线")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(canOpen ? Color.indigo : .secondary)
            }
            if !mark.note.isEmpty {
                Text(mark.note).font(.subheadline.weight(.medium)).foregroundStyle(.indigo)
                    .lineLimit(2).accessibilityIdentifier("sessionNote-" + work.rowKey)
            }
            Text("\(item.tool) · \(work.device.name)").font(.subheadline).foregroundStyle(.secondary)
            HStack {
                Text(Date(timeIntervalSince1970: item.updated), style: .relative)
                Text("· \(item.ref.prefix(6))").monospaced()
            }.font(.caption).foregroundStyle(.secondary)
        }.padding(.vertical, 4).contentShape(Rectangle())
        return HStack(spacing: 4) {
            if canOpen {
                Button { choose(work) } label: { summary }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("openSession-" + work.rowKey)
            } else {
                summary.accessibilityElement(children: .combine)
                    .accessibilityIdentifier("sessionInfo-" + work.rowKey)
            }
            if SessionReplies.allowed(on: work.device) {
                Button { reading = work } label: {
                    Image(systemName: "text.bubble").frame(width: 42, height: 44)
                }
                .buttonStyle(.borderless).disabled(!connected)
                .accessibilityLabel("查看 \(item.project) 的 \(item.tool) 最近回复")
                .accessibilityIdentifier("recentReplies-" + work.id)
            }
            Menu {
                Button(mark.pinned ? "取消置顶" : "置顶会话",
                       systemImage: mark.pinned ? "pin.slash" : "pin") {
                    fleet.updateMark(work) { $0.pinned = !mark.pinned }
                }
                Button(mark.note.isEmpty ? "添加备注" : "编辑备注", systemImage: "pencil") {
                    guard fleet.canMark(work) else { return }
                    editing = work
                    note = fleet.sessionMarks[work].note
                    showNote = true
                }
            } label: {
                Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
            }
            .buttonStyle(.borderless)
            .disabled(!connected)
            .accessibilityLabel("管理 \(item.project) 会话 \(item.ref.prefix(6))")
            .accessibilityValue(mark.pinned ? "已置顶" : "未置顶")
            .accessibilityIdentifier("sessionMark-" + work.rowKey)
        }
    }
}

struct ActivityPage: View {
    @EnvironmentObject private var fleet: Fleet
    @State private var search = ""
    @State private var activeOnly = false
    @State private var searching = false

    private var filtered: [LocatedJob] {
        fleet.jobs.filter { job in
            let values = job.device.searchNames + [job.item.prompt, job.item.result ?? "", job.item.project ?? ""]
            return (!activeOnly || job.item.active) &&
                (search.isEmpty || values.joined(separator: " ").localizedCaseInsensitiveContains(search))
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("动态分类", selection: $fleet.activityTab) {
                    Text("任务").tag(0)
                    Text("会话").tag(1)
                    Text(fleet.attentionCount > 0 ? "待处理 \(fleet.attentionCount)" : "待处理").tag(2)
                    Text("协作").tag(3)
                }.pickerStyle(.segmented).padding()
                if fleet.activityTab == 0 {
                    List {
                        ForEach(filtered) { job in
                            Button { fleet.open(job) } label: { JobRow(job: job) }.buttonStyle(.plain)
                        }
                    }
                    .overlay {
                        if filtered.isEmpty {
                            ContentUnavailableView("暂无任务", systemImage: "checklist",
                                                   description: Text("助手的执行进度、待确认操作和结果会显示在这里。"))
                        }
                    }
                    .searchable(text: $search, prompt: "搜索任务和结果")
                    .refreshable { await fleet.refresh() }
                } else if fleet.activityTab == 1 {
                    SessionList { fleet.open($0) }
                } else if fleet.activityTab == 3 {
                    PlanList()
                } else {
                    ReviewInbox()
                }
            }
            .navigationTitle("动态")
            .onAppear { if fleet.displaySessions { fleet.activityTab = 1; fleet.displaySessions = false } }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("搜索全部", systemImage: "magnifyingglass") { searching = true }
                        .accessibilityIdentifier("activitySearch")
                }
                if fleet.activityTab == 0 {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(activeOnly ? "显示全部" : "仅未完成", systemImage: activeOnly ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle") {
                            activeOnly.toggle()
                        }
                    }
                }
            }
            .sheet(isPresented: $searching) { SearchSheet() }
        }
    }
}

struct Preferences: View {
    @EnvironmentObject private var fleet: Fleet
    @EnvironmentObject private var notifications: WorkspaceNotifications
    @Environment(\.dismiss) private var dismiss
    @AppStorage("mode") private var mode: Autonomy = .autonomous
    @AppStorage("automaticChat") private var automaticChat = true
    @AppStorage("automaticResume") private var automaticResume = false
    @State private var direct = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    NavigationLink {
                        NotificationSettings()
                    } label: {
                        HStack {
                            Label("通知", systemImage: "bell.badge")
                            Spacer()
                            Text(notifications.active ? "已开启" : "未开启").foregroundStyle(.secondary)
                        }
                    }.accessibilityIdentifier("notificationPreferences")
                }
                Section {
                    ForEach(Autonomy.allCases) { value in
                        Button { mode = value } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(value.title).foregroundStyle(.primary)
                                    Text(value.detail).font(.footnote).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if value == mode { Image(systemName: "checkmark") }
                            }.padding(.vertical, 4)
                        }
                    }
                } header: { Text("执行模式") } footer: {
                    Text("执行模式适用于助手发起的任务。设备端的授权始终生效。")
                }
                if mode == .custom {
                    Section("自动执行") {
                        Toggle("助手对话", isOn: $automaticChat)
                        Toggle("续接已有会话", isOn: $automaticResume)
                        NavigationLink {
                            ExecutionRulesPage()
                        } label: { Label("设备和项目规则", systemImage: "list.bullet.rectangle") }
                            .accessibilityIdentifier("executionRules")
                    }
                }
                Section("主机") {
                    if fleet.hosts.isEmpty {
                        LabeledContent("OpenClaw", value: "未连接")
                    } else {
                        NavigationLink { HostPicker() } label: {
                            LabeledContent("默认主机", value: fleet.host?.name ?? "请选择")
                        }.accessibilityIdentifier("assistantHost")
                    }
                    if let host = fleet.host, fleet.supportsAssistantSettings(host) {
                        NavigationLink { AssistantSettingsPage(device: host) } label: {
                            Label("模型与记忆", systemImage: "brain.head.profile")
                        }.accessibilityIdentifier("assistantSettings")
                        NavigationLink { UsagePage(device: host) } label: {
                            Label("用量与费用", systemImage: "chart.bar")
                        }.accessibilityIdentifier("assistantUsage")
                    }
                    Button("管理设备") { dismiss(); fleet.selection = 1 }
                }
                Section {
                    Button("直连 OpenClaw 网关") { direct = true }
                } footer: {
                    Text("高级选项需要网关管理员令牌，并使用网关自身的权限策略。常规使用请通过设备配对。")
                }
                if let url = Bundle.main.url(forResource: "SwiftTerm-LICENSE", withExtension: "txt"),
                   let license = try? String(contentsOf: url, encoding: .utf8) {
                    Section("开源许可") {
                        NavigationLink("SwiftTerm") {
                            ScrollView { Text(verbatim: license).font(.footnote).textSelection(.enabled).padding() }
                                .navigationTitle("SwiftTerm").navigationBarTitleDisplayMode(.inline)
                        }
                    }
                }
            }
            .navigationTitle("个人设置")
            .toolbar { Button("完成") { dismiss() } }
            .sheet(isPresented: $direct) { DirectChat() }
        }
    }
}

private struct HostPicker: View {
    @EnvironmentObject private var fleet: Fleet
    @State private var choice: Device?
    @State private var checking: String?
    @State private var issue: String?

    var body: some View {
        List {
            Section {
                ForEach(fleet.hosts) { device in
                    let selected = device.client == fleet.host?.client
                    let allowed = device.grants.contains("chat")
                    let online = fleet.online[device.id] != nil
                    Button {
                        guard !selected else { return }
                        issue = nil
                        choice = device
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "server.rack").foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 5) {
                                Text(device.name).fontWeight(.medium).foregroundStyle(.primary)
                                Text((allowed ? (online ? "在线" : "未连接") : "无对话权限") +
                                     " · 配对尾号 " + device.pairedPhoneSuffix)
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if checking == device.client { ProgressView() }
                            else if selected { Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(.indigo) }
                        }.padding(.vertical, 4).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                        .accessibilityIdentifier("chooseHost-" + device.name)
                        .accessibilityValue(selected ? "默认主机" : "")
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .disabled(!allowed || checking != nil)
                }
            } header: { Text("智能体主机") } footer: {
                Text("新对话、跨设备会话匹配和新建协作使用默认主机。旧对话和计划留在原主机，记忆和设备授权不会转移。主机离线时不会自动切换。")
            }
            if let issue {
                Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
        }
        .navigationTitle("默认主机").navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("更换默认主机？", isPresented: Binding(get: { choice != nil },
                            set: { if !$0 { choice = nil } }), titleVisibility: .visible, presenting: choice) { device in
            Button("设为默认主机") { checking = device.client }
            Button("取消", role: .cancel) {}
        } message: { device in
            Text("将使用 \(device.name)（配对尾号 \(device.pairedPhoneSuffix)）。已有对话会留在原主机。点「新对话」即可使用新主机。")
        }
        .task(id: checking) {
            guard let checking else { return }
            defer { if self.checking == checking { self.checking = nil } }
            guard let candidate = fleet.hosts.first(where: { $0.client == checking }) else {
                issue = "这台主机已解除配对。"
                return
            }
            do { try await fleet.chooseHost(candidate) }
            catch { if !Task.isCancelled { issue = "未切换主机。" + error.localizedDescription } }
        }
    }
}
