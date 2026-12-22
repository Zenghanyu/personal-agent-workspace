import SwiftUI

/// Only opaque identifiers may cross the boundary between system notifications and the app.
struct RequestRoute: Hashable, Sendable, Identifiable {
    enum Kind: String, Sendable { case review, job, result, device, delivery, plan }
    let client: String
    let kind: Kind
    let id: String

    var key: String { "workspace.\(client).\(kind.rawValue).\(id)" }
    var userInfo: [String: String] { ["workspace": key] }

    init(client: String, kind: Kind, id: String) {
        self.client = client
        self.kind = kind
        self.id = id.lowercased()
    }

    init?(key: String) {
        let parts = key.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 4, parts[0] == "workspace",
              parts[1].utf8.count == 24, parts[1].utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              let kind = Kind(rawValue: parts[2]) else { return nil }
        if kind == .delivery {
            guard BarkLink.isHex(parts[3], length: 64) else { return nil }
        } else {
            guard let uuid = UUID(uuidString: parts[3]), uuid.uuidString.lowercased() == parts[3] else { return nil }
        }
        self.init(client: parts[1], kind: kind, id: parts[3])
    }
}

struct RequestSummary: Identifiable, Equatable, Sendable {
    let id: RequestRoute
    let device, project, agent, caption: String
    let question: Bool
    let expires: Double?
    var desktop = false
    var context: String { "\(device) · \(project) · \(agent)" }
    var symbol: String { question ? "questionmark.bubble.fill" : "hand.raised.fill" }
    var tint: Color { question ? .indigo : .orange }
}

extension Fleet {
    var requests: [RequestSummary] {
        let reviews = pendingReviews.sorted { $0.review.expires < $1.review.expires }.map { entry in
            let item = entry.review
            return RequestSummary(id: .init(client: entry.device.client, kind: .review, id: item.id),
                device: entry.device.name, project: item.project, agent: item.tool,
                caption: item.permission ? "需要你授权" : "等你回答", question: !item.permission, expires: item.expires,
                desktop: item.job == nil)
        }
        return reviews + waitingJobs.map { job in
            RequestSummary(id: .init(client: job.device.client, kind: .job, id: job.item.id),
                device: job.device.name, project: job.item.project ?? "助手对话", agent: agentName(job),
                caption: "请确认是否执行", question: false, expires: nil)
        }
    }

    func finish(_ route: RequestRoute, message: String) {
        guard request == route else { return }
        request = nil
        receipt = .confirmed(message)
    }
}

enum AssistantReceipt: Equatable {
    case confirmed(String)
    case unavailable(String)

    var message: String {
        switch self {
        case .confirmed(let message), .unavailable(let message): message
        }
    }
    var symbol: String {
        switch self {
        case .confirmed: "checkmark.circle.fill"
        case .unavailable: "exclamationmark.triangle.fill"
        }
    }
}

struct ReviewBanner: View {
    @EnvironmentObject private var fleet: Fleet
    var select: (RequestRoute) -> Void

    var body: some View {
        VStack(spacing: 4) {
            if let receipt = fleet.receipt {
                Label(receipt.message, systemImage: receipt.symbol)
                    .font(.callout).foregroundStyle(.primary)
                    .padding(.horizontal).padding(.vertical, 6)
                    .task(id: receipt) {
                        do { try await Task.sleep(for: .seconds(4)) } catch { return }
                        if fleet.receipt == receipt { fleet.receipt = nil }
                    }
            }
            if let first = fleet.requests.first {
                HStack(spacing: 8) {
                    Button { select(first.id) } label: {
                        HStack(spacing: 12) {
                            Image(systemName: first.symbol).foregroundStyle(first.tint).font(.title3)
                            VStack(alignment: .leading, spacing: 5) {
                                Text("\(first.agent) \(first.caption)").font(.subheadline.bold())
                                Text("\(first.device) · \(first.project)").font(.caption).foregroundStyle(.secondary)
                            }.multilineTextAlignment(.leading).lineLimit(2)
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                        }.padding(.vertical, 12).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityIdentifier("reviewBanner")
                    RequestMenu()
                }
                .padding(.horizontal, 14)
                .background(first.tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 16))
                .padding(.horizontal, 16).padding(.vertical, 4)
            }
        }.background(.background)
    }
}

struct RequestMenu: View {
    @EnvironmentObject private var fleet: Fleet

    var body: some View {
        let items = fleet.requests
        if items.count > 1 {
            Menu {
                ForEach(items) { request in
                    Button { fleet.request = request.id } label: {
                        Label(request.context + "\n" + request.caption,
                              systemImage: fleet.request == request.id ? "checkmark" : request.symbol)
                    }
                }
            } label: {
                Label("\(items.count) 条", systemImage: "list.bullet").font(.subheadline.weight(.medium))
                    .frame(minHeight: 44)
            }.accessibilityLabel("查看全部 \(items.count) 条请求")
        }
    }
}

struct AssistantRequestPanel: View {
    let route: RequestRoute
    @EnvironmentObject private var fleet: Fleet
    @Environment(\.scenePhase) private var phase
    @State private var checking = true
    @State private var verified = false
    @State private var fullJob: WorkItem?
    @State private var retry = 0
    @State private var sending = false
    @State private var failure: String?
    @State private var confirm = false

    private var device: Device? { fleet.devices.first { $0.client == route.client } }
    private var entry: LocatedReview? {
        guard route.kind == .review else { return nil }
        return fleet.pendingReviews.first { $0.device.client == route.client && $0.review.id == route.id }
    }
    private var job: LocatedJob? {
        guard let device, let fullJob, fullJob.id == route.id,
              fleet.online[device.id]?.grants.contains(fullJob.action) == true else { return nil }
        if route.kind == .job {
            guard fleet.waitingJobs.contains(where: {
                $0.device.client == route.client && $0.item.id == route.id
            }) else { return nil }
        } else if route.kind != .result { return nil }
        // The activity feed only carries the first 128 characters. Never approve a truncated prompt.
        return LocatedJob(device: device, item: fullJob)
    }

    var body: some View {
        Group {
            if checking {
                ProgressView("正在核对请求")
            } else if verified, let entry {
                ReviewForm(entry: entry) { action in
                    let message = action == "answer" ? "回答已提交" : action == "allow" ? "已提交单次授权" : "已提交拒绝"
                    fleet.finish(route, message: "\(message) · \(entry.device.name)")
                }
            } else if verified, route.kind == .result, let job {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Label(job.device.name, systemImage: job.device.icon).font(.headline)
                        Text(job.item.project ?? "助手对话").font(.title2.bold())
                        Label(job.item.title, systemImage: job.item.icon).foregroundStyle(job.item.tint)
                        Text(verbatim: job.item.prompt).foregroundStyle(.secondary)
                        Divider()
                        if let reply = job.item.result { Text(verbatim: reply).textSelection(.enabled) }
                        TaskDeliveries(item: job.item, device: job.device)
                        if let code = job.item.error {
                            Text(WorkFailure(code: code).localizedDescription).foregroundStyle(.red)
                        }
                        Button("查看完整对话") { fleet.open(job) }.buttonStyle(.borderedProminent)
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(20)
                }
            } else if verified, let job {
                confirmation(job)
            } else {
                ContentUnavailableView {
                    Label("当前无法处理", systemImage: "clock")
                } description: {
                    Text(failure ?? "请求已处理、已撤销或超时。未执行新的操作。")
                } actions: {
                    if device != nil { Button("重新核对") { checking = true; retry += 1 } }
                    Button("返回对话") { fleet.request = nil }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay { if phase != .active { Color(.systemBackground).ignoresSafeArea() } }
        .task(id: retry) {
            defer { checking = false }
            failure = nil
            verified = false
            guard let device else { failure = "这台设备已解除配对。"; return }
            do {
                try await fleet.verifyConnection(to: device)
                if route.kind == .job || route.kind == .result {
                    let current = try await Node(device).job(route.id)
                    guard current.id == route.id, route.kind != .result || !current.active else { throw NodeError.reply }
                    fullJob = current
                    fleet.record(current, on: device)
                } else {
                    try await fleet.verifyReview(route, on: device)
                }
                verified = true
            } catch {
                failure = WorkFailure.describe(error)
            }
        }
    }

    private func confirmation(_ job: LocatedJob) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Label(job.device.name, systemImage: job.device.icon).font(.headline)
                Text(job.item.project ?? "助手对话").font(.title2.bold())
                Text(fleet.agentName(job) + " · 等你确认后开始").foregroundStyle(.secondary)
                Divider()
                Text(verbatim: job.item.prompt).textSelection(.enabled)
                if job.item.output == "requested" { DeliveryConsent() }
                if let failure { Text(failure).foregroundStyle(.red) }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(20)
        }
        .safeAreaInset(edge: .bottom) {
            HStack(spacing: 14) {
                Button("拒绝", role: .destructive) { update(job, approve: false) }.buttonStyle(.bordered)
                Button { confirm = true } label: {
                    Text("确认执行").frame(maxWidth: .infinity)
                }.buttonStyle(.borderedProminent)
            }.controlSize(.large).disabled(sending || phase != .active)
                .padding().background(.regularMaterial)
        }
        .confirmationDialog("确认执行本次任务？", isPresented: $confirm, titleVisibility: .visible) {
            Button("确认执行一次") { update(job, approve: true) }
            Button("返回核对", role: .cancel) {}
        } message: { Text("\(job.device.name) · \(job.item.project ?? "助手对话") · \(fleet.agentName(job))") }
    }

    private func update(_ current: LocatedJob, approve: Bool) {
        guard !sending, phase == .active, job?.item == current.item else { return }
        sending = true
        Task {
            defer { sending = false }
            do {
                let item = try await Node(current.device).update(current.item.id, approve: approve)
                fleet.record(item, on: current.device)
                fleet.finish(route, message: approve ? "已确认执行" : "已拒绝任务")
            } catch {
                failure = WorkFailure.describe(error)
                await fleet.refresh(current.device)
            }
        }
    }
}
