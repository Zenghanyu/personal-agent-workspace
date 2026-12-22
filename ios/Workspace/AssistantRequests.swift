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
    @State private var reconnecting = false
    @State private var fullJob: WorkItem?
    @State private var retry = 0
    @State private var failure: String?
    @State private var warning: String?
    @State private var confirm = false
    @State private var legacyStop = false

    private var device: Device? { fleet.devices.first { $0.client == route.client } }
    private var sending: Bool { fleet.jobUpdates[route] == .sending }
    private var active: Bool { phase == .active && fleet.selection == 0 && fleet.request == route }
    private var job: LocatedJob? {
        guard let device, let fullJob, fullJob.id == route.id, let status = fleet.online[device.id],
              fullJob.readable(with: status.grants) else { return nil }
        if let known = fleet.history[device.id]?.first(where: { $0.id == route.id }),
           known.state != fullJob.state, !fullJob.canFollow(known) { return nil }
        return LocatedJob(device: device, item: fullJob)
    }

    var body: some View {
        ZStack {
            if let device, route.kind == .review {
                ReviewDetail(device: device, identifier: route.id) { action in
                    let message = action == "answer" ? "回答已提交" : action == "allow" ? "已提交单次授权" : "已提交拒绝"
                    fleet.finish(route, message: "\(message) · \(device.name)")
                }
            } else if let failure = device == nil ? "这台设备已解除配对。" : failure {
                ContentUnavailableView {
                    Label("当前无法处理", systemImage: "clock")
                } description: {
                    Text(failure)
                } actions: {
                    if device != nil { Button("重新核对") { retry += 1 } }
                    Button("返回对话") { fleet.request = nil }
                }
            } else if sending {
                ProgressView("正在提交决定")
            } else if !checking, !reconnecting, fleet.jobUpdates[route] != .uncertain, let job {
                if route.kind == .job && job.item.state == "waiting" { confirmation(job) }
                else { status(job) }
            } else {
                ReviewCheckProgress(uncertain: fleet.jobUpdates[route] == .uncertain, reconnecting: reconnecting) {
                    retry += 1
                }.id(retry)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay { if phase != .active { Color(.systemBackground).ignoresSafeArea() } }
        .onChange(of: active) {
            if !active { checking = true; confirm = false; legacyStop = false }
        }
        .task(id: active && !sending ? retry : nil) {
            guard active, !sending, let device, route.kind == .job || route.kind == .result else { return }
            await check(device, revision: retry)
        }
    }

    @MainActor private func check(_ device: Device, revision: Int) async {
        func current() -> Bool {
            fleet.request == route && self.device?.id == device.id && retry == revision && !sending
        }
        checking = true
        failure = nil
        reconnecting = false
        do {
            let node = try Node(device)
            var verify = true
            while current() {
                let item = try await ReadRecovery.recover(current: current, reconnecting: {
                    reconnecting = $0
                    if $0 { verify = true; confirm = false; legacyStop = false }
                }) {
                    if verify || fleet.online[device.id] == nil {
                        try await fleet.verifyConnection(to: device)
                        verify = false
                    }
                    return try await node.job(route.id)
                }
                guard let status = fleet.online[device.id], item.readable(with: status.grants) else {
                    throw NodeError.forbidden
                }
                guard route.kind != .result || !item.active else { throw NodeError.reply }
                if let fullJob, !item.matches(fullJob) || !item.canFollow(fullJob) { throw NodeError.reply }
                if fleet.jobUpdates[route] == .uncertain {
                    warning = item.state == "waiting" ? "设备仍在等待确认，请核对后再操作。" : "未收到操作回执，以下是设备返回的最新状态。"
                }
                fleet.settled(route, state: item.state)
                if fullJob != item {
                    fullJob = item
                    fleet.record(item, on: device)
                }
                checking = false
                guard item.active else { return }
                try await Task.sleep(for: .seconds(3))
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, current() else { return }
            failure = WorkFailure.describe(error)
            fullJob = nil
        }
    }

    private func status(_ job: LocatedJob) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Label(job.device.name, systemImage: job.device.icon).font(.headline)
                Text(job.item.project ?? "助手对话").font(.title2.bold())
                if let warning { Text(warning).foregroundStyle(.secondary) }
                Label(job.item.title, systemImage: job.item.icon).foregroundStyle(job.item.tint)
                    .accessibilityIdentifier("requestJobState")
                Text(verbatim: job.item.prompt).foregroundStyle(.secondary)
                Divider()
                if let reply = job.item.result { Text(verbatim: reply).textSelection(.enabled) }
                ReplyExportButton(job: job)
                TaskDeliveries(item: job.item, device: job.device)
                if let code = job.item.error {
                    Text(WorkFailure(code: code).localizedDescription).foregroundStyle(.red)
                }
                Button("查看完整对话") { fleet.open(job) }.buttonStyle(.borderedProminent)
            }.frame(maxWidth: .infinity, alignment: .leading).padding(20)
        }
    }

    private func confirmation(_ job: LocatedJob) -> some View {
        let legacy = fleet.jobUpdates[route] == .legacy
        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Label(job.device.name, systemImage: job.device.icon).font(.headline)
                Text(job.item.project ?? "助手对话").font(.title2.bold())
                Text(fleet.agentName(job) + " · 等你确认后开始").foregroundStyle(.secondary)
                Divider()
                Text(verbatim: job.item.prompt).textSelection(.enabled)
                if job.item.output == "requested" { DeliveryConsent() }
                if legacy {
                    Text("此设备不支持单独拒绝。取消任务也会停止已经开始的工作。").foregroundStyle(.orange)
                } else if let warning { Text(warning).foregroundStyle(.orange) }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(20)
        }
        .safeAreaInset(edge: .bottom) {
            HStack(spacing: 14) {
                Button(legacy ? "取消任务…" : "拒绝", role: .destructive) {
                    if legacy { legacyStop = true } else { update(job, .decline) }
                }.buttonStyle(.bordered)
                Button { confirm = true } label: {
                    Text("确认执行").frame(maxWidth: .infinity)
                }.buttonStyle(.borderedProminent)
            }.controlSize(.large).disabled(sending || !active)
                .padding().background(.regularMaterial)
        }
        .alert("确认执行本次任务？", isPresented: $confirm) {
            Button("确认执行一次") { update(job, .approve) }
            Button("返回核对", role: .cancel) {}
        } message: { Text("\(job.device.name) · \(job.item.project ?? "助手对话") · \(fleet.agentName(job))") }
        .alert("即使任务已开始也要停止吗？", isPresented: $legacyStop) {
            Button("确认取消并停止", role: .destructive) { update(job, .cancel) }
            Button("返回核对", role: .cancel) {}
        } message: { Text("\(job.device.name) · \(job.item.project ?? "助手对话")") }
    }

    private func update(_ current: LocatedJob, _ control: JobControl) {
        guard active, !sending, !checking, !reconnecting, job?.item == current.item else { return }
        warning = nil
        checking = true
        retry += 1
        Task {
            let item = await fleet.send(control, for: current)
            guard fleet.request == route else { return }
            if let item, let message = control.receipt(for: item) {
                fleet.finish(route, message: "\(message) · \(current.device.name)")
            } else {
                retry += 1
            }
        }
    }
}
