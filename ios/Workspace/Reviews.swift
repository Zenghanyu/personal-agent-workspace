import SwiftUI

/// Only format the exact two-field payload produced by the Claude Code adapter.
/// Unknown fields, duplicate keys or ambiguous paths must keep the full raw view.
struct ReviewFileWrite {
    let path: String
    let name: String
    let content: String

    init?(_ item: AgentReview) {
        guard item.permission, item.tool == "Claude Code", item.title == "Write",
              item.detail.utf8.count <= 65_536,
              let fields = try? JSONDecoder().decode([String: String].self, from: Data(item.detail.utf8)),
              fields.count == 2, let path = fields["file_path"], let content = fields["content"],
              path.first == "/", path.last != "/", !path.contains("\\"),
              path.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil,
              let name = path.split(separator: "/").last, name != ".", name != "..",
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        // A dictionary decoder alone silently coalesces repeated JSON keys.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        guard let encodedPath = try? encoder.encode(path),
              let encodedContent = try? encoder.encode(content) else { return nil }
        let a = "\"file_path\": " + String(decoding: encodedPath, as: UTF8.self)
        let b = "\"content\": " + String(decoding: encodedContent, as: UTF8.self)
        guard item.detail.utf8.elementsEqual("{\n  \(a),\n  \(b)\n}".utf8) ||
                item.detail.utf8.elementsEqual("{\n  \(b),\n  \(a)\n}".utf8) else { return nil }
        self.name = String(name)
        self.path = path
        self.content = content
    }
}

struct AgentReview: Decodable, Identifiable, Equatable, Sendable {
    struct Question: Decodable, Identifiable, Equatable, Sendable {
        struct Choice: Decodable, Identifiable, Equatable, Sendable {
            let label, description: String
            var id: String { label }
        }
        let id, header, text: String
        let choices: [Choice]
        let multiple, allowText: Bool
    }

    let id, tool, project, kind, title, detail, state: String
    let ref, job, decision: String?
    let created, updated, expires: Double
    let questions: [Question]

    var permission: Bool { kind == "permission" }
    var receipt: String? {
        switch state {
        case "sent": "设备已保存决定，等待电脑端读取。"
        case "received":
            switch decision {
            case "answer": "电脑端已读取回答。"
            case "allow": "电脑端已读取单次批准。执行结果请查看原任务。"
            case "deny": "电脑端已读取拒绝决定。"
            default: "电脑端已读取决定。"
            }
        case "cancelled": "请求已取消，不能再提交。"
        case "expired": "请求已过期，电脑端没有取走决定。"
        default: nil
        }
    }

    func canRead(_ grants: [String]) -> Bool {
        job == nil ? grants.contains("review") : grants.contains("resume") && grants.contains("sessions")
    }

    func sameSource(as earlier: Self) -> Bool {
        id == earlier.id && job == earlier.job && ref == earlier.ref && tool == earlier.tool &&
            project == earlier.project && kind == earlier.kind && created == earlier.created &&
            expires == earlier.expires
    }

    // Never infer an original task by project, recency or a session on a different device.
    func verifyTask(_ task: WorkItem, grants: [String]) throws {
        guard canRead(grants), task.readable(with: grants) else { throw NodeError.forbidden }
        guard let job, let ref, !ref.isEmpty, job == task.id, task.ref == ref,
              task.project == project, task.action == "resume", task.created <= created,
              task.state == "running" || (receipt != nil &&
                ["completed", "failed", "cancelled", "interrupted"].contains(task.state)) else {
            throw WorkFailure(code: "review_source_changed")
        }
    }

    static func match(_ items: [Self], id: String) throws -> Self {
        // Earlier nodes can return the entire history even with the identifier filter.
        let matches = items.filter { $0.id == id }
        guard let entry = matches.first else { throw WorkFailure(code: "review_missing") }
        guard matches.count == 1, entry.state == "pending" || entry.receipt != nil else { throw NodeError.reply }
        return entry
    }
    var caption: String {
        switch state {
        case "pending": permission ? "请求授权" : "需要回答"
        case "sent": "等待电脑读取"
        case "received":
            switch decision {
            case "allow": "已允许本次请求"
            case "answer": "已回答"
            default: "已拒绝"
            }
        case "expired": "已过期"
        default: "已取消"
        }
    }
    var symbol: String { permission ? "hand.raised.fill" : "questionmark.bubble.fill" }
    var tint: Color { permission ? .orange : .indigo }
}

struct LocatedReview: Identifiable {
    let device: Device
    let review: AgentReview
    var id: String { device.client + "/" + review.id }
}

struct ReviewReply: Encodable {
    let action: String
    var answers: [String: [String]] = [:]
}

struct ReviewDraft {
    var selected: [String: [String]] = [:]
    var written: [String: String] = [:]

    mutating func choose(_ choice: String, for question: AgentReview.Question) {
        written[question.id] = nil
        var values = selected[question.id] ?? []
        if values.contains(choice) {
            values.removeAll { $0 == choice }
        } else if question.multiple {
            values.append(choice)
        } else {
            values = [choice]
        }
        selected[question.id] = values
    }

    mutating func write(_ text: String, for question: AgentReview.Question) {
        written[question.id] = text
        if !text.isEmpty { selected[question.id] = nil }
    }

    func answer(_ item: AgentReview) -> ReviewReply? {
        guard !item.permission, !item.questions.isEmpty else { return nil }
        var answers: [String: [String]] = [:]
        for question in item.questions {
            let text = (written[question.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let values = selected[question.id] ?? []
            if !text.isEmpty {
                guard question.allowText, text.count <= 3000 else { return nil }
                answers[question.id] = [text]
            } else {
                guard !values.isEmpty, question.multiple || values.count == 1,
                      Set(values).isSubset(of: Set(question.choices.map(\.label))) else { return nil }
                answers[question.id] = values
            }
        }
        return ReviewReply(action: "answer", answers: answers)
    }
}

extension Node {
    func reviews(identifier: String? = nil) async throws -> [AgentReview] {
        var query = [URLQueryItem(name: "history", value: "true")]
        if let identifier {
            guard UUID(uuidString: identifier) != nil else { throw NodeError.reply }
            query.append(URLQueryItem(name: "identifier", value: identifier))
        }
        return try await get("reviews", query: query)
    }

    func respond(to review: AgentReview, with reply: ReviewReply) async throws {
        struct Receipt: Decodable { let state: String }
        guard UUID(uuidString: review.id) != nil else { throw NodeError.reply }
        let receipt: Receipt = try await post("reviews/\(review.id)/reply", reply)
        guard receipt.state == "sent" else { throw NodeError.reply }
    }
}

extension Fleet {
    var allReviews: [LocatedReview] {
        devices.flatMap { device in
            (reviewItems[device.id] ?? []).map { LocatedReview(device: device, review: $0) }
        }.sorted { $0.review.updated > $1.review.updated }
    }

    var pendingReviews: [LocatedReview] {
        allReviews.filter { $0.review.state == "pending" && $0.review.expires > Date().timeIntervalSince1970 }
    }

    var waitingJobs: [LocatedJob] { jobs.filter {
        $0.item.state == "waiting" && online[$0.device.id]?.grants.contains($0.item.action) == true
    } }
    var attentionCount: Int { pendingReviews.count + waitingJobs.count }

    func agentName(_ job: LocatedJob) -> String {
        if job.item.action == "chat" { return "OpenClaw" }
        return sessions.first { $0.id == job.item.ref && $0.device.id == job.device.id }?.session.tool ?? "会话接续"
    }
}

struct ReviewInbox: View {
    @EnvironmentObject private var fleet: Fleet
    @State private var selected: LocatedReview?
    @State private var query = ""

    private func matches(_ values: [String]) -> Bool {
        query.isEmpty || values.joined(separator: " ").localizedCaseInsensitiveContains(query)
    }

    var body: some View {
        let records = fleet.allReviews.filter { matches($0.device.searchNames + [$0.review.project, $0.review.tool, $0.review.title]) }
        let active = records.filter { $0.review.state == "pending" }
        let past = records.filter { $0.review.state != "pending" }
        let waiting = fleet.waitingJobs.filter { matches($0.device.searchNames + [$0.item.project ?? "", $0.item.prompt]) }
        List {
            if !active.isEmpty {
                Section("等待你的 Agent") {
                    ForEach(active) { entry in
                        Button { selected = entry } label: {
                            HStack {
                                reviewRow(entry)
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityIdentifier("reviewRequest")
                    }
                }
            }
            if !waiting.isEmpty {
                Section("任务开始前确认") {
                    ForEach(waiting) { job in
                        Button { fleet.open(job) } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                Text("\(job.device.name) · \(job.item.project ?? "助手对话")").font(.headline)
                                Text(fleet.agentName(job)).font(.caption).foregroundStyle(.secondary)
                                Text(job.item.prompt).font(.subheadline).lineLimit(3)
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 6).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }
            }
            if !past.isEmpty {
                Section("处理记录") {
                    ForEach(past) { entry in
                        Button { selected = entry } label: {
                            HStack {
                                reviewRow(entry)
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityIdentifier("reviewHistory")
                    }
                }
            }
        }
        .overlay {
            if records.isEmpty && waiting.isEmpty {
                if query.isEmpty {
                    QuietState(title: "暂无待处理请求", symbol: "checkmark.bubble")
                } else { ContentUnavailableView.search(text: query) }
            }
        }
        .searchable(text: $query, prompt: "设备、项目或 Agent")
        .refreshable { await fleet.refresh(); await fleet.refreshReviews() }
        .sheet(item: $selected) { entry in
            NavigationStack {
                ReviewDetail(device: entry.device, identifier: entry.review.id) { _ in selected = nil }
                .navigationTitle("请求详情").navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("关闭") { selected = nil } }
            }
        }
    }

    private func reviewRow(_ entry: LocatedReview) -> some View {
        let item = entry.review
        let open = item.state == "pending"
        return VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline) {
                Label(entry.device.name, systemImage: entry.device.icon)
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Label(item.caption, systemImage: item.symbol)
                    .font(.caption.weight(.medium)).foregroundStyle(open ? item.tint : .secondary)
            }
            Text(item.project).font(.headline)
            HStack {
                Text(item.tool)
                Spacer()
                ActivityTime(timestamp: item.updated)
            }.font(.caption).foregroundStyle(.secondary)
            if open {
                Text(verbatim: item.questions.first?.text ?? item.title).font(.callout).lineLimit(2)
            }
        }.padding(.vertical, 6)
    }
}

struct ReviewDetail: View {
    let device: Device
    let identifier: String
    let submitted: (String) -> Void
    @EnvironmentObject private var fleet: Fleet
    @Environment(\.scenePhase) private var phase
    @State private var record: AgentReview?
    @State private var original: WorkItem?
    @State private var draft = ReviewDraft()
    @State private var sending = false
    @State private var reconnecting = false
    @State private var checking = true
    @State private var uncertain = false
    @State private var revision = 0
    @State private var failure: String?
    @State private var rejection: String?

    private var paired: Bool { fleet.devices.contains { $0.client == device.client && $0.id == device.id } }
    private var canRead: Bool {
        guard let record, let status = fleet.online[device.id] else { return false }
        return record.canRead(status.grants)
    }
    private var unavailable: String? {
        if !paired { return "这台设备已解除配对。" }
        if let failure { return failure }
        if let record, let status = fleet.online[device.id], !record.canRead(status.grants) {
            return NodeError.forbidden.localizedDescription
        }
        return nil
    }

    var body: some View {
        ZStack {
            if let unavailable {
                ContentUnavailableView {
                    Label("当前无法处理", systemImage: "exclamationmark.circle")
                } description: {
                    Text(unavailable)
                } actions: {
                    if paired { Button("重新核对") { revision += 1 } }
                }
            } else if checking || uncertain || reconnecting || record == nil || !canRead {
                ReviewCheckProgress(uncertain: uncertain, reconnecting: reconnecting) {
                    guard phase == .active, !sending, paired else { return }
                    revision += 1
                }.id(revision).disabled(sending || phase != .active)
            } else if let record, let receipt = record.receipt {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Label(device.name, systemImage: device.icon).font(.headline)
                        Text("\(record.project) · \(record.tool)").foregroundStyle(.secondary)
                        Label(record.caption, systemImage: record.state == "sent" ? "clock" : "doc.text")
                            .font(.title2.bold()).accessibilityIdentifier("reviewReceipt")
                        Text(receipt)
                        Text(Date(timeIntervalSince1970: record.updated), style: .time)
                            .font(.caption).foregroundStyle(.secondary)
                        if record.job != nil {
                            Divider()
                            ReviewOutcome(device: device, review: record)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(20)
                }
            } else if let record {
                ReviewForm(entry: LocatedReview(device: device, review: record), original: original, draft: $draft,
                           sending: sending, failure: rejection) { reply in submit(reply, for: record) }
            }
        }
        .interactiveDismissDisabled(sending)
        .overlay { if phase != .active { Color(.systemBackground).ignoresSafeArea() } }
        .onChange(of: phase) { if phase != .active { checking = true } }
        .task(id: phase == .active ? revision : nil) {
            guard phase == .active, !sending, paired, !Task.isCancelled else { return }
            await check(revision)
        }
    }

    // The list may temporarily disappear offline, or drop this item off the last page.
    // Keep the draft only in this detail view and verify the exact request before showing controls.
    @MainActor private func check(_ expected: Int) async {
        func current() -> Bool { paired && !sending && expected == revision }
        failure = nil
        checking = true
        reconnecting = false
        do {
            let node = try Node(device)
            var verify = true
            while current() {
                let (item, source) = try await ReadRecovery.recover(current: current, reconnecting: {
                    reconnecting = $0
                    if $0 { verify = true }
                }) {
                    let refreshSource = verify || fleet.online[device.id] == nil
                    if refreshSource {
                        try await fleet.verifyConnection(to: device)
                        verify = false
                    }
                    let rows = try await node.reviews(identifier: identifier)
                    let value = try AgentReview.match(rows, id: identifier)
                    if let record, !value.sameSource(as: record) || (value.state == "pending" && value != record) {
                        throw WorkFailure(code: "review_source_changed")
                    }
                    var source: WorkItem?
                    if value.state == "pending", let job = value.job {
                        // The activity list truncates long prompts. Read the exact task on this pairing.
                        if !refreshSource, let original { source = original }
                        else { source = try await node.job(job) }
                    }
                    return (value, source)
                }
                guard let status = fleet.online[device.id], item.canRead(status.grants) else {
                    throw NodeError.forbidden
                }
                if let source {
                    try item.verifyTask(source, grants: status.grants)
                    if let original, !source.matches(original) {
                        throw WorkFailure(code: "review_source_changed")
                    }
                }
                if original != source { original = source }
                if item.state == "pending" {
                    if uncertain { rejection = "设备尚未记录决定，请重新核对后提交。" }
                } else {
                    draft = ReviewDraft()
                    rejection = nil
                    if record?.state == "pending" {
                        fleet.clearReview(LocatedReview(device: device, review: item))
                    }
                }
                uncertain = false
                if record != item { record = item }
                checking = false
                if item.state != "pending" && item.state != "sent" { return }
                try await Task.sleep(for: .seconds(3))
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled && current() else { return }
            failure = WorkFailure.describe(error)
            record = nil
            original = nil
            draft = ReviewDraft()
        }
    }

    private func submit(_ reply: ReviewReply, for item: AgentReview) {
        guard !checking, !sending, !uncertain, paired, canRead, !reconnecting, phase == .active, item == record,
              item.state == "pending", item.expires > Date().timeIntervalSince1970 else { return }
        if item.job != nil {
            guard let original, let status = fleet.online[device.id],
                  (try? item.verifyTask(original, grants: status.grants)) != nil else { return }
        }
        sending = true
        rejection = nil
        revision += 1
        Task {
            do {
                try await Node(device).respond(to: item, with: reply)
                draft = ReviewDraft()
                fleet.clearReview(LocatedReview(device: device, review: item))
                submitted(reply.action)
                await fleet.refreshReviews(for: device)
            } catch {
                // Never repeat the POST, including after a timeout or a lost success response.
                if case NodeError.response(422, _) = error {
                    rejection = WorkFailure.describe(error)
                } else {
                    uncertain = true
                    reconnecting = true
                }
                sending = false
                revision += 1
            }
        }
    }
}

struct ReviewCheckProgress: View {
    let uncertain: Bool
    let reconnecting: Bool
    let recheck: () -> Void
    @State private var slow = false

    var body: some View {
        VStack(spacing: 16) {
            ProgressView(uncertain ? "未收到回执，正在核对，不会自动重发" :
                         reconnecting ? "连接暂时中断，正在重新核对请求" : "正在核对请求")
                .accessibilityIdentifier("checkingReview")
            if slow {
                Button("重新核对", action: recheck).buttonStyle(.bordered)
                    .accessibilityIdentifier("recheckReview")
            }
        }
        .task {
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            slow = true
        }
    }
}

private struct ReviewInstruction: View {
    let task: WorkItem
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { expanded.toggle() } label: {
                HStack {
                    Label("原任务", systemImage: "text.bubble").font(.subheadline.bold())
                    Spacer()
                    Text(Date(timeIntervalSince1970: task.created), format: .dateTime.month().day().hour().minute())
                        .font(.caption).foregroundStyle(.secondary)
                    Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption)
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(expanded ? "收起原任务" : "展开原任务")
            .accessibilityIdentifier("reviewInstruction")
            Text(verbatim: task.prompt).font(.callout)
                .lineLimit(expanded ? nil : 2).fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled).accessibilityIdentifier("reviewPrompt")
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
    }
}

/// A receipt only says whether the adapter collected a decision. Read the task
/// separately and only on request. No task controls or local copy of the reply.
private struct ReviewOutcome: View {
    let device: Device
    let review: AgentReview
    @EnvironmentObject private var fleet: Fleet
    @Environment(\.scenePhase) private var phase
    @State private var expanded = false
    @State private var task: WorkItem?
    @State private var errorMessage: String?
    @State private var retry = 0

    private var readable: Bool {
        guard let status = fleet.online[device.id] else { return false }
        return review.canRead(status.grants) && fleet.devices.contains {
            $0.client == device.client && $0.id == device.id && review.canRead($0.grants)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Button {
                expanded.toggle()
                task = nil
                errorMessage = nil
            } label: {
                Label(expanded ? "收起原任务" : "查看原任务和结果",
                      systemImage: expanded ? "chevron.up" : "doc.text.magnifyingglass")
            }
            .accessibilityIdentifier("reviewOutcome")
            if expanded && readable && phase == .active {
                if let errorMessage {
                    Text(errorMessage).font(.callout).foregroundStyle(.secondary)
                    Button("重新读取原任务") { retry += 1 }
                } else if let task {
                    ReviewInstruction(task: task)
                    Label("任务" + task.title, systemImage: task.icon)
                        .foregroundStyle(task.tint).accessibilityIdentifier("reviewTaskState")
                    if let reply = task.result, !reply.isEmpty {
                        Text(verbatim: reply).textSelection(.enabled).accessibilityIdentifier("reviewTaskResult")
                    }
                    if let code = task.error {
                        Text(WorkFailure(code: code).localizedDescription).foregroundStyle(.secondary)
                    }
                    TaskDeliveries(item: task, device: device, tool: review.tool)
                } else {
                    ProgressView("正在读取原任务")
                }
            }
        }
        .onChange(of: phase) { if phase != .active { task = nil } }
        .task(id: expanded && readable && phase == .active ? retry : nil) {
            guard expanded, readable, phase == .active, let job = review.job else { return }
            task = nil
            errorMessage = nil
            do {
                try await fleet.verifyConnection(to: device)
                let node = try Node(device)
                while !Task.isCancelled && readable {
                    let latest = try await node.job(job)
                    try Task.checkCancellation()
                    guard expanded, readable, let status = fleet.online[device.id] else { return }
                    try review.verifyTask(latest, grants: status.grants)
                    if let task, !latest.matches(task) || !latest.canFollow(task) {
                        throw WorkFailure(code: "review_source_changed")
                    }
                    if task != latest { task = latest }
                    if !latest.active { return }
                    try await Task.sleep(for: .seconds(4))
                }
            } catch {
                guard !Task.isCancelled, expanded, readable else { return }
                task = nil
                errorMessage = WorkFailure.describe(error)
            }
        }
    }
}

private struct ReviewForm: View {
    let entry: LocatedReview
    let original: WorkItem?
    @Binding var draft: ReviewDraft
    let sending: Bool
    let failure: String?
    let send: (ReviewReply) -> Void
    @Environment(\.scenePhase) private var phase
    @FocusState private var writing: Bool
    @State private var confirm = false

    private var item: AgentReview { entry.review }

    var body: some View {
        let file = ReviewFileWrite(item)
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 8) {
                    Label(entry.device.name, systemImage: entry.device.icon).font(.headline)
                    Label(item.project, systemImage: "folder").font(.title2.bold())
                    Text(item.tool + (item.job == nil ? " · 电脑发起" : " · 手机任务")).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading)
                if let original { ReviewInstruction(task: original) }
                Divider()
                if let file {
                    VStack(alignment: .leading, spacing: 7) {
                        Label("写入文件", systemImage: "doc.badge.plus").font(.subheadline)
                            .foregroundStyle(.secondary)
                        Text(verbatim: file.name).font(.title3.bold()).textSelection(.enabled)
                        Text(verbatim: file.path).font(.system(.footnote, design: .monospaced))
                            .foregroundStyle(.secondary).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("writePath")
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Text("写入内容").font(.subheadline.weight(.medium))
                        if file.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Text(file.content.isEmpty ? "内容为空" : "仅含空白字符")
                                .font(.callout).foregroundStyle(.orange)
                        }
                        if !file.content.isEmpty { literalBlock(file.content).accessibilityIdentifier("writeContent") }
                    }
                    DisclosureGroup("原始请求") { literalBlock(item.detail).padding(.top, 6) }
                        .font(.subheadline)
                } else {
                    Text(verbatim: item.title).font(.title3.bold())
                    if !item.detail.isEmpty { literalBlock(item.detail) }
                }
                ForEach(item.questions) { question in
                    questionBody(question)
                }
                if item.permission {
                    Label(file == nil ? "请核对设备、项目和完整操作。允许后，Agent 可能立即执行。" :
                            "允许后可能立即覆盖同名文件。", systemImage: "exclamationmark.shield")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if let failure { Text(failure).font(.callout).foregroundStyle(.red) }
            }
            .padding(20).background { Color(.systemBackground).onTapGesture { writing = false } }
        }
        .scrollDismissesKeyboard(.interactively)
        .background { Color(.systemBackground).onTapGesture { writing = false } }
        .safeAreaInset(edge: .bottom) { controls }
        .navigationBarTitleDisplayMode(.inline)
        .alert("仅允许这一次？", isPresented: $confirm) {
            Button("仅允许这一次") { submit(ReviewReply(action: "allow")) }
            Button("返回核对", role: .cancel) {}
        } message: {
            let action = file.map { "写入 " + $0.name } ?? item.title
            Text(verbatim: "\(entry.device.name) · \(item.project) · \(item.tool)\n\(action)")
        }
        .disabled(sending)
    }

    private func literalBlock(_ value: String) -> some View {
        Text(verbatim: value).font(.system(.callout, design: .monospaced))
            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            .padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
    }

    @ViewBuilder private func questionBody(_ q: AgentReview.Question) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if !q.header.isEmpty { Text(verbatim: q.header).font(.caption.bold()).foregroundStyle(.secondary) }
            Text(verbatim: q.text).font(.headline).textSelection(.enabled)
            if q.multiple { Text("可多选").font(.caption).foregroundStyle(.secondary) }
            ForEach(q.choices) { choice in
                let chosen = draft.selected[q.id]?.contains(choice.label) == true
                Button {
                    writing = false
                    draft.choose(choice.label, for: q)
                } label: {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: chosen ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(chosen ? Color.indigo : .secondary)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(verbatim: choice.label).font(.body.weight(.medium))
                            if !choice.description.isEmpty {
                                Text(verbatim: choice.description).font(.callout).foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 0)
                    }.padding(12).background(chosen ? Color.indigo.opacity(0.10) : Color(.secondarySystemBackground),
                                              in: RoundedRectangle(cornerRadius: 14))
                }.buttonStyle(.plain).accessibilityAddTraits(chosen ? .isSelected : [])
            }
            if q.allowText {
                TextField(q.choices.isEmpty ? "输入回答" : "或输入其他回答",
                          text: Binding(get: { draft.written[q.id] ?? "" },
                                        set: { draft.write($0, for: q) }), axis: .vertical)
                    .focused($writing).accessibilityIdentifier("reviewAnswer").lineLimit(1...8).padding(12)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
            }
        }
    }

    private var controls: some View {
        TimelineView(.periodic(from: .now, by: 1)) { timeline in
            let expiry = Date(timeIntervalSince1970: item.expires)
            let expired = expiry <= timeline.date
            VStack(spacing: 12) {
                if expired {
                    Text("已超过请求时限，不能再提交。").font(.callout).foregroundStyle(.secondary)
                } else {
                    HStack {
                        Image(systemName: "clock")
                        Text(expiry, style: .timer).monospacedDigit()
                        Text("后失效，超时不会批准")
                    }.font(.caption).foregroundStyle(.secondary)
                    HStack(spacing: 14) {
                        Button("拒绝", role: .destructive) { submit(ReviewReply(action: "deny")) }
                            .buttonStyle(.bordered)
                        if sending { ProgressView().frame(maxWidth: .infinity) }
                        else if item.permission {
                            Button { confirm = true } label: {
                                Text("允许本次操作").frame(maxWidth: .infinity)
                            }.buttonStyle(.borderedProminent)
                        } else {
                            Button { if let answer = draft.answer(item) { submit(answer) } } label: {
                                Text("发送回答").frame(maxWidth: .infinity)
                            }.buttonStyle(.borderedProminent).disabled(draft.answer(item) == nil)
                        }
                    }.controlSize(.large).disabled(sending || phase != .active)
                }
            }.padding(16).frame(maxWidth: .infinity).background(.regularMaterial)
        }
    }

    private func submit(_ reply: ReviewReply) {
        writing = false
        send(reply)
    }
}
