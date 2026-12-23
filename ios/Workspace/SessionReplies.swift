import SwiftUI

struct SessionReplies: Decodable, Equatable, Sendable {
    let ref, project, tool: String
    let messages: [String]
    let hidden: Bool

    static func allowed(on device: Device) -> Bool {
        device.grants.contains("sessions") && device.grants.contains("replies")
    }

    func checked(for session: AgentSession) throws -> Self {
        guard ref == session.ref, BarkLink.isHex(ref, length: 32), project == session.project, tool == session.tool,
              messages.count <= 3, messages.allSatisfy({
                  !$0.isEmpty && $0.unicodeScalars.count <= 3000 && !$0.contains("\0")
              }) else { throw NodeError.reply }
        return self
    }
}

extension Node {
    func recentReplies(for session: AgentSession) async throws -> SessionReplies {
        guard BarkLink.isHex(session.ref, length: 32) else { throw NodeError.reply }
        let value: SessionReplies = try await get("sessions/\(session.ref)/replies")
        return try value.checked(for: session)
    }
}

extension LocatedSession {
    var canResume: Bool {
        session.state == "idle" && session.resumable &&
            device.grants.contains("sessions") && device.grants.contains("resume")
    }

    func matchesSource(_ source: LocatedSession) -> Bool {
        device.client == source.device.client && device.id == source.device.id &&
            device.address == source.device.address && id == source.id &&
            session.tool == source.session.tool && session.project == source.session.project
    }
}

struct SessionRepliesPage: View {
    @EnvironmentObject private var fleet: Fleet
    @Environment(\.scenePhase) private var phase
    @Environment(\.dismiss) private var dismiss
    let source: LocatedSession
    var select: ((LocatedSession) -> Void)? = nil
    @State private var snapshot: SessionReplies?
    @State private var issue: String?
    @State private var refresh = UUID()
    @State private var reconnecting = false
    @State private var viewed: Observation?
    @State private var requested: Observation?
    @State private var handoffIssue: String?

    private struct Observation: Equatable {
        let refresh: UUID
        let session: AgentSession
    }

    private var current: LocatedSession? {
        fleet.sessions.first {
            $0.matchesSource(source) && SessionReplies.allowed(on: $0.device) && fleet.online[$0.device.id] != nil
        }
    }

    private var active: Bool { phase == .active && current != nil }
    private var observation: Observation? {
        guard phase == .active, let current else { return nil }
        return Observation(refresh: refresh, session: current.session)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent("电脑", value: source.device.name)
                    if active, let current {
                        LabeledContent("项目", value: current.session.project)
                        LabeledContent("工具", value: current.session.tool)
                        LabeledContent("会话", value: String(current.id.prefix(6)))
                        let note = fleet.sessionMarks[current].note
                        if !note.isEmpty { LabeledContent("本机备注", value: note) }
                        LabeledContent("状态", value: current.session.label)
                        let steps = fleet.recentSteps(for: current)
                        if !steps.isEmpty {
                            SessionProgress(steps: steps)
                        }
                    }
                }
                if !active {
                    Label("请确认设备在线且仍允许查看回复。", systemImage: "lock")
                        .accessibilityIdentifier("sessionReplyUnavailable")
                } else if reconnecting {
                    ProgressView("正在重新读取原会话…")
                        .accessibilityIdentifier("reconnectingReplies")
                } else if let issue {
                    Text(issue).foregroundStyle(.secondary)
                    Button("重新读取") { refresh = UUID() }
                } else if let snapshot, let viewed, viewed == observation {
                    if let handoffIssue { Text(handoffIssue).font(.callout).foregroundStyle(.secondary) }
                    if select != nil, let current, current.canResume {
                        Section {
                            Button("在助手中接续", systemImage: "arrow.turn.down.right") { requested = viewed }
                                .disabled(requested != nil)
                                .accessibilityIdentifier("continueOriginalSession")
                        } footer: {
                            Text("仅选择这个会话。核对草稿后，点发送才会交给电脑。")
                        }
                    }
                    Section {
                        if snapshot.messages.isEmpty {
                            Text("暂时没有可显示的完整答复。").foregroundStyle(.secondary)
                        } else if current?.session.state == "busy" {
                            Text("会话仍在工作，下面显示的是此前已完成的答复。")
                                .font(.callout).foregroundStyle(.secondary)
                                .accessibilityIdentifier("earlierSessionReplies")
                        }
                        ForEach(snapshot.messages.indices, id: \.self) { index in
                            Text(verbatim: snapshot.messages[index])
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 6)
                                .accessibilityIdentifier("sessionReply\(index)")
                        }
                        if snapshot.hidden {
                            Label("已隐藏可能含敏感信息或过长的答复。", systemImage: "eye.slash")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    } header: {
                        Text("最近答复 · 最新在前")
                    } footer: {
                        Text("仅在本页打开时读取，最多显示 3 条。答复不会自动填入草稿。")
                    }
                    .privacySensitive()
                } else {
                    ProgressView("正在从电脑读取…")
                }
            }
            .navigationTitle("最近回复").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("刷新", systemImage: "arrow.clockwise") { refresh = UUID() }
                        .disabled(!active || requested != nil)
                }
            }
            .task(id: observation) { await observe() }
            .task(id: requested) { if let requested { await handoff(requested) } }
            .onChange(of: refresh) { handoffIssue = nil }
            .onChange(of: phase) { if phase != .active { requested = nil } }
            .onDisappear { snapshot = nil; requested = nil }
        }
    }

    @MainActor
    private func handoff(_ expected: Observation) async {
        defer { if requested == expected { requested = nil } }
        guard let select, let before = current, before.canResume, requested == expected,
              observation == expected, viewed == expected, snapshot != nil else { return }
        do {
            try await fleet.verifyConnection(to: before.device)
            try await fleet.refreshForHandoff([before.device])
            try Task.checkCancellation()
            guard let live = current, live.canResume, requested == expected,
                  observation == expected, viewed == expected, snapshot != nil, !reconnecting else {
                throw WorkFailure(code: "session_changed")
            }
            select(live)
        } catch {
            guard !Task.isCancelled else { return }
            handoffIssue = WorkFailure.describe(error)
        }
    }

    @MainActor
    private func observe() async {
        guard !Task.isCancelled else { return }
        snapshot = nil
        issue = nil
        reconnecting = false
        guard let expected = observation else { return }
        while !Task.isCancelled, observation == expected {
            do {
                let value = try await ReadRecovery.recover(current: { observation == expected }, reconnecting: { waiting in
                    guard !Task.isCancelled, observation == expected else { return }
                    reconnecting = waiting
                    if waiting { snapshot = nil }
                }) {
                    try await Node(source.device).recentReplies(for: expected.session)
                }
                guard !Task.isCancelled, observation == expected else { return }
                viewed = expected
                snapshot = value
                try await Task.sleep(for: .seconds(current?.session.state == "busy" ? 5 : 15))
            } catch {
                guard !Task.isCancelled, observation == expected else { return }
                snapshot = nil
                if case NodeError.response(409, "replies_unavailable") = error {
                    issue = "会话已变化或当前记录格式不可用。请刷新会话列表。"
                } else {
                    issue = error.localizedDescription
                }
                return
            }
        }
    }
}
