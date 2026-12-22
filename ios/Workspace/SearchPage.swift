import SwiftUI

struct SearchSheet: View {
    var project: SearchProject? = nil
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var fleet: Fleet
    var body: some View {
        NavigationStack {
            SearchPage(project: project) { dismiss() }
        }
        .onChange(of: fleet.request) { if fleet.request != nil { dismiss() } }
        .onChange(of: fleet.openedDelivery) { if fleet.openedDelivery != nil { dismiss() } }
        .onChange(of: fleet.alertedDevice) { if fleet.alertedDevice != nil { dismiss() } }
        .onChange(of: fleet.conversation) { dismiss() }
    }
}

private struct SearchPage: View {
    let project: SearchProject?
    let close: () -> Void
    @EnvironmentObject private var fleet: Fleet
    @Environment(\.scenePhase) private var phase
    @State private var query = ""
    @State private var scope: FinderKind?
    @State private var results = FinderResults()
    @State private var revision = 0
    @State private var limit = 80
    @State private var older = SearchHistory()
    @State private var fetching = false
    @State private var failure: String?
    @State private var firstSearch = true
    @FocusState private var editing: Bool

    private struct Change: Equatable {
        let query: String
        let scope: FinderKind?
        let revision, limit: Int
        let active: Bool
    }
    private var change: Change {
        Change(query: query, scope: scope, revision: revision, limit: limit, active: phase == .active)
    }
    private var kinds: [FinderKind] {
        FinderKind.allCases.filter { project == nil || ![.project, .device].contains($0) }
    }
    private var projectDevice: Device? { fleet.devices.first { $0.client == project?.client } }

    var body: some View {
        VStack(spacing: 0) {
            filters
            List {
                if let project, let device = projectDevice {
                    tools(device, name: project.name)
                }
                if query.isEmpty && scope == nil && project == nil {
                    Section("试试这样找") {
                        ForEach(["可接续的会话","昨天的文件","等我授权的项目","失败的任务"], id: \.self) { phrase in
                            Button { query = phrase; editing = false } label: {
                                Label(phrase, systemImage: "magnifyingglass")
                            }
                        }
                    }
                }
                Section {
                    if firstSearch {
                        ProgressView()
                    } else if results.total == 0 {
                        ContentUnavailableView("没有符合条件的内容", systemImage: "magnifyingglass",
                            description: Text("试试设备名、项目名、文件类型或日期。用双引号搜索原文。"))
                    } else {
                        ForEach(results.rows) { row in
                            if let device = fleet.devices.first(where: { $0.client == row.id.client }) {
                                hit(row, on: device)
                            }
                        }
                        if results.total > results.rows.count {
                            Button("显示更多结果") { limit += 80 }
                        }
                    }
                } header: {
                    if !firstSearch { Text("匹配 \(results.total) 项") }
                } footer: {
                    Text("在本机匹配已同步的名称、状态和任务摘要。默认每台设备最近 40 条任务，搜索词不会发给助手。")
                }
                if !nextPages.isEmpty {
                    Button {
                        editing = false
                        Task { await earlier() }
                    } label: {
                        if fetching { ProgressView() } else { Label("载入更早任务", systemImage: "clock.arrow.circlepath") }
                    }.disabled(fetching)
                }
            }
            .scrollDismissesKeyboard(.immediately)
            .refreshable { await fleet.refresh(); await fleet.refreshReviews() }
        }
        .navigationTitle(project?.name ?? "搜索全部").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("关闭", systemImage: "xmark") { close() }.accessibilityIdentifier("closeSearch")
            }
        }
        .task(id: change) { await evaluate(change) }
        .onReceive(fleet.objectWillChange) { _ in revision += 1 }
        .onChange(of: query) { limit = 80 }
        .onChange(of: scope) { limit = 80 }
        .onChange(of: fleet.devices) { results = FinderResults(); revision += 1 }
        .alert("搜索提示", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("知道了") { failure = nil }
        } message: { Text(failure ?? "") }
        .opacity(phase == .active ? 1 : 0)
    }

    private var filters: some View {
        VStack(spacing: 12) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("设备、项目、任务或文件", text: $query)
                    .autocorrectionDisabled().textInputAutocapitalization(.never)
                    .focused($editing).submitLabel(.search)
                    .accessibilityIdentifier("workspaceQuery")
                if !query.isEmpty {
                    Button("清除", systemImage: "xmark.circle.fill") { query = "" }
                        .labelStyle(.iconOnly).foregroundStyle(.secondary).accessibilityIdentifier("clearQuery")
                }
            }.padding(10).background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
                .padding(.horizontal)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    chip(nil)
                    ForEach(kinds, id: \.self) { kind in chip(kind) }
                }.padding(.horizontal)
            }
        }.padding(.vertical, 10)
    }

    private func chip(_ kind: FinderKind?) -> some View {
        let active = kind == scope
        return Button(kind?.rawValue ?? "全部") { scope = kind; editing = false }
            .font(.subheadline.weight(.medium))
            .padding(.horizontal, 13).padding(.vertical, 7)
            .foregroundStyle(active ? Color.white : .primary)
            .background(active ? Color.indigo : Color.secondary.opacity(0.12), in: Capsule())
            .accessibilityAddTraits(active ? [.isSelected] : [])
            .accessibilityIdentifier("filter." + (kind?.rawValue ?? "all"))
    }

    @ViewBuilder private func tools(_ device: Device, name: String) -> some View {
        if let status = fleet.online[device.id], status.projects.contains(name) {
            Section(device.name) {
                if status.grants.contains("terminal") {
                    NavigationLink { ShellList(device: device, project: name) } label: {
                        Label("项目终端", systemImage: "terminal")
                    }
                }
                if status.grants.contains("preview") {
                    NavigationLink { ProjectSites(device: device, project: name) } label: {
                        Label("项目网页", systemImage: "safari")
                    }
                }
                if Set(status.grants).isDisjoint(with: ["terminal","preview"]) {
                    Label("已连接", systemImage: "checkmark.circle").foregroundStyle(.secondary)
                }
            }
        } else {
            Text(device.name + " · 当前仅显示已同步的内容").font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func hit(_ row: FinderRow, on device: Device) -> some View {
        switch row.kind {
        case .device:
            NavigationLink { DevicePage(device: device) } label: { SearchLabel(row: row) }
        case .project:
            NavigationLink {
                SearchPage(project: .init(client: device.client, name: row.title), close: close)
            } label: { SearchLabel(row: row) }
        case .file:
            if fleet.canReadFiles(device) {
                NavigationLink {
                    if let file = fleet.deliveries[device.client]?.files.first(where: { $0.id == row.id.item }),
                       file.cache.map({ $0.expires > Date().timeIntervalSince1970 }) ?? true {
                        DeliveryDetail(file: file, device: device)
                    } else {
                        ContentUnavailableView("文件已移除或过期", systemImage: "clock")
                    }
                } label: { SearchLabel(row: row) }
            }
        default:
            Button { select(row, device) } label: { SearchLabel(row: row) }.buttonStyle(.plain)
        }
    }

    private func select(_ row: FinderRow, _ device: Device) {
        guard let active = fleet.searchSources(in: project, history: older).first(where: { $0.device.client == row.id.client }),
              active.online else { failure = "设备离线，请在重新连接后打开。"; return }
        let source = active.matching(project, now: Date().timeIntervalSince1970)
        switch row.kind {
        case .request:
            guard let item = source.requests.first(where: { $0.id.key == row.id.item }) else {
                failure = "请求已处理或过期。"; return
            }
            fleet.openNotice(item.id)
        case .job:
            guard let job = source.jobs.first(where: { $0.id == row.id.item }) else {
                failure = "这条任务已不可用。"; return
            }
            fleet.open(LocatedJob(device: device, item: job))
        case .session:
            guard let session = source.sessions.first(where: { $0.ref == row.id.item }),
                  session.state == "idle", session.resumable, device.grants.contains("resume"),
                  fleet.online[device.id]?.grants.contains("resume") == true else {
                failure = "仅可接续设备已授权的空闲会话。"; return
            }
            fleet.open(LocatedSession(device: device, session: session))
        default: return
        }
        close()
    }

    private var nextPages: [(Device, Double)] {
        fleet.devices.compactMap { device in
            guard project == nil || device.client == project?.client, fleet.online[device.id] != nil,
                  let current = fleet.history[device.id], let cursor = older.cursor(device, current: current)
            else { return nil }
            return (device, cursor)
        }
    }

    private func earlier() async {
        guard !fetching else { return }
        fetching = true
        defer { fetching = false; revision += 1 }
        var failed = [String]()
        for (device, cursor) in nextPages {
            do {
                let tasks = try await Node(device).jobs(before: cursor)
                guard let live = fleet.devices.first(where: { $0.client == device.client }),
                      fleet.history[live.id] != nil else { continue }
                older.append(tasks, for: live, before: cursor)
            } catch { failed.append(device.name) }
        }
        if !failed.isEmpty { failure = failed.joined(separator: "、") + " 暂时无法载入更早任务。" }
    }

    private func evaluate(_ change: Change) async {
        guard change.active else { return }
        do { try await Task.sleep(for: .milliseconds(130)) } catch { return }
        older.prune(fleet.devices, current: fleet.history)
        let sources = fleet.searchSources(in: project, history: older)
        let project = project
        let search = Task.detached(priority: .userInitiated) {
            let now = Date()
            let visible = sources.map { $0.matching(project, now: now.timeIntervalSince1970) }
            return FinderQuery(change.query, scope: change.scope, now: now)
                .run(visible, limit: change.limit, withinProject: project != nil)
        }
        let updated = await withTaskCancellationHandler { await search.value } onCancel: { search.cancel() }
        guard !Task.isCancelled, self.change == change else { return }
        results = updated
        firstSearch = false
    }
}

private struct SearchLabel: View {
    let row: FinderRow
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: row.symbol).font(.title3)
                .foregroundStyle(row.kind == .request ? Color.orange : .indigo).frame(width: 24)
            VStack(alignment: .leading, spacing: 5) {
                Text(row.title).font(.body.weight(.medium)).foregroundStyle(.primary).lineLimit(2)
                Text(row.detail).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                HStack {
                    Text(row.kind.rawValue)
                    if let time = row.time { Text(Date(timeIntervalSince1970: time), style: .relative) }
                }.font(.caption).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.padding(.vertical, 4).contentShape(Rectangle()).accessibilityElement(children: .combine)
    }
}
