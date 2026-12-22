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

struct SessionRepliesPage: View {
    @EnvironmentObject private var fleet: Fleet
    @Environment(\.scenePhase) private var phase
    @Environment(\.dismiss) private var dismiss
    let source: LocatedSession
    @State private var snapshot: SessionReplies?
    @State private var issue: String?
    @State private var refresh = UUID()

    private var current: LocatedSession? {
        fleet.sessions.first {
            $0.device.client == source.device.client && $0.device.id == source.device.id &&
            $0.device.address == source.device.address && $0.id == source.id &&
            $0.session.tool == source.session.tool && $0.session.project == source.session.project &&
            SessionReplies.allowed(on: $0.device) && fleet.online[$0.device.id] != nil
        }
    }

    private var active: Bool { phase == .active && current != nil }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent("电脑", value: source.device.name)
                    LabeledContent("项目", value: source.session.project)
                    LabeledContent("工具", value: source.session.tool)
                    if let session = current?.session {
                        LabeledContent("状态", value: session.label)
                    }
                }
                if !active {
                    Label("请确认设备在线且仍允许查看回复。", systemImage: "lock")
                } else if let issue {
                    Text(issue).foregroundStyle(.secondary)
                    Button("重新读取") { refresh = UUID() }
                } else if let snapshot {
                    Section {
                        if snapshot.messages.isEmpty {
                            Text("暂时没有可显示的完整答复。").foregroundStyle(.secondary)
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
                        Text("仅在本页打开时读取，最多显示 3 条。这里不会发送消息或接管会话。")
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
                    Button("刷新", systemImage: "arrow.clockwise") { refresh = UUID() }.disabled(!active)
                }
            }
            .task(id: active ? refresh : nil) { await observe() }
            .onDisappear { snapshot = nil }
        }
    }

    @MainActor
    private func observe() async {
        snapshot = nil
        issue = nil
        guard active else { return }
        while !Task.isCancelled, active {
            do {
                let value = try await Node(source.device).recentReplies(for: source.session)
                guard !Task.isCancelled, active else { return }
                snapshot = value
                try await Task.sleep(for: .seconds(current?.session.state == "busy" ? 5 : 15))
            } catch {
                guard !Task.isCancelled else { return }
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
