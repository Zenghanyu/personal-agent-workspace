import SwiftUI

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
    func reviews() async throws -> [AgentReview] {
        try await get("reviews", query: [URLQueryItem(name: "history", value: "true")])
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
        allReviews.filter { $0.review.state == "pending" }
    }

    var waitingJobs: [LocatedJob] { jobs.filter { $0.item.state == "waiting" } }
    var attentionCount: Int { pendingReviews.count + waitingJobs.count }

    func agentName(_ job: LocatedJob) -> String {
        if job.item.action == "chat" { return "OpenClaw" }
        return sessions.first { $0.id == job.item.ref && $0.device.id == job.device.id }?.session.tool ?? "会话接续"
    }
}

struct ReviewBanner: View {
    @EnvironmentObject private var fleet: Fleet
    var body: some View {
        if let first = fleet.pendingReviews.first {
            summary(first.device, project: first.review.project, agent: first.review.tool,
                    caption: first.review.caption, symbol: first.review.symbol, tint: first.review.tint)
        } else if let job = fleet.waitingJobs.first {
            summary(job.device, project: job.item.project ?? "助手对话", agent: fleet.agentName(job),
                    caption: "确认执行", symbol: "hand.raised.fill", tint: .orange)
        }
    }

    private func summary(_ device: Device, project: String, agent: String,
                         caption: String, symbol: String, tint: Color) -> some View {
        Button {
            fleet.activityTab = 2
            fleet.selection = 3
        } label: {
            HStack(spacing: 12) {
                Image(systemName: symbol).foregroundStyle(tint).font(.title3)
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(device.name) · \(project)").font(.subheadline.bold()).lineLimit(2)
                    Text("\(agent) · \(caption)").font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Text("\(fleet.attentionCount) 条待处理").font(.caption.weight(.medium))
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
            }
            .padding(13).background(tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain).padding(.horizontal, 16).padding(.vertical, 4)
        .background(.background).accessibilityIdentifier("reviewBanner")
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
        let records = fleet.allReviews.filter { matches([$0.device.name, $0.review.project, $0.review.tool, $0.review.title]) }
        let active = records.filter { $0.review.state == "pending" }
        let past = records.filter { $0.review.state != "pending" }
        let waiting = fleet.waitingJobs.filter { matches([$0.device.name, $0.item.project ?? "", $0.item.prompt]) }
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
                Section("处理记录") { ForEach(past) { reviewRow($0) } }
            }
        }
        .overlay {
            if records.isEmpty && waiting.isEmpty {
                if query.isEmpty {
                    ContentUnavailableView("暂无待处理请求", systemImage: "checkmark.bubble",
                        description: Text("连接的 Agent 需要授权或询问你时，会在这里显示设备和项目。"))
                } else { ContentUnavailableView.search(text: query) }
            }
        }
        .searchable(text: $query, prompt: "设备、项目或 Agent")
        .refreshable { await fleet.refresh(); await fleet.refreshReviews() }
        .sheet(item: $selected) { entry in
            ReviewDetail(entry: entry)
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
                Text(Date(timeIntervalSince1970: item.updated), style: .relative)
            }.font(.caption).foregroundStyle(.secondary)
            if open {
                Text(verbatim: item.questions.first?.text ?? item.title).font(.callout).lineLimit(2)
            }
        }.padding(.vertical, 6)
    }
}

private struct ReviewDetail: View {
    let entry: LocatedReview
    @EnvironmentObject private var fleet: Fleet
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @FocusState private var writing: Bool
    @State private var draft = ReviewDraft()
    @State private var sending = false
    @State private var failure: String?
    @State private var confirm = false

    private var item: AgentReview { entry.review }
    private var connected: Bool {
        fleet.online[entry.device.id] != nil && fleet.pendingReviews.contains { $0.id == entry.id }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(entry.device.name, systemImage: entry.device.icon).font(.headline)
                        Label(item.project, systemImage: "folder").font(.title2.bold())
                        Text(item.tool + (item.job == nil ? " · 电脑发起" : " · 手机任务")).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    Divider()
                    Text(verbatim: item.title).font(.title3.bold())
                    if !item.detail.isEmpty {
                        Text(verbatim: item.detail).font(.system(.callout, design: .monospaced))
                            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 14))
                    }
                    ForEach(item.questions) { question in
                        questionBody(question)
                    }
                    if item.permission {
                        Label("请核对设备、项目和完整操作。允许后，Agent 可能立即执行。", systemImage: "exclamationmark.shield")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if let failure { Text(failure).font(.callout).foregroundStyle(.red) }
                }
                .padding(20).background { Color(.systemBackground).onTapGesture { writing = false } }
            }
            .scrollDismissesKeyboard(.interactively)
            .safeAreaInset(edge: .bottom) { controls }
            .navigationTitle(item.caption).navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("关闭") { dismiss() }.disabled(sending) }
            .confirmationDialog("仅允许这一次？", isPresented: $confirm, titleVisibility: .visible) {
                Button("仅允许这一次") { submit(ReviewReply(action: "allow")) }
                Button("返回核对", role: .cancel) {}
            } message: {
                Text("\(entry.device.name) · \(item.project) · \(item.tool)\n\(item.title)")
            }
            .interactiveDismissDisabled(sending)
            .overlay { if phase != .active { Color(.systemBackground).ignoresSafeArea() } }
        }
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
                    .focused($writing).lineLimit(1...8).padding(12)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
            }
        }
    }

    private var controls: some View {
        TimelineView(.periodic(from: .now, by: 1)) { timeline in
            let expiry = Date(timeIntervalSince1970: item.expires)
            let expired = expiry <= timeline.date
            VStack(spacing: 12) {
                if !connected || expired {
                    Text("请求已结束或设备离线，请回到列表刷新。").font(.callout).foregroundStyle(.secondary)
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
        guard connected, !sending, phase == .active, item.expires > Date().timeIntervalSince1970 else { return }
        sending = true
        writing = false
        failure = nil
        Task {
            defer { sending = false }
            do {
                try await Node(entry.device).respond(to: item, with: reply)
                await fleet.refreshReviews(for: entry.device)
                dismiss()
            } catch {
                failure = WorkFailure.describe(error)
                await fleet.refreshReviews(for: entry.device)
            }
        }
    }
}
