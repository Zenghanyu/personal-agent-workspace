import SwiftUI

/// A compact status line that leaves space for the answer while it arrives.
struct ThinkingLine: View {
    var title = "思考中"
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var phase
    @Environment(\.colorScheme) private var scheme
    @ScaledMetric(relativeTo: .subheadline) private var size: CGFloat = 5

    var body: some View {
        HStack(spacing: 8) {
            if reduceMotion || phase != .active {
                indicator(phase: nil)
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 30)) { tick in
                    let time = tick.date.timeIntervalSinceReferenceDate
                    indicator(phase: time.truncatingRemainder(dividingBy: 2.1) / 2.1)
                }
            }
            Spacer(minLength: 6)
        }.frame(minHeight: 44)
    }

    private func indicator(phase: Double?) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: size * 0.65) {
                ForEach(0..<3, id: \.self) { index in
                    let beat = max(0, 1 - abs((phase ?? 0) - 0.16 - Double(index) * 0.09) / 0.16)
                    let lift = phase == nil ? 0 : (1 - cos(.pi * beat)) * 0.5
                    Circle()
                        .fill(.indigo)
                        .frame(width: size, height: size)
                        .opacity(0.5 + 0.5 * lift)
                        .offset(y: size * (0.12 - lift * 0.85))
                }
            }
            Text(title).font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                .overlay {
                    if let phase {
                        GeometryReader { geometry in
                            LinearGradient(colors: [.clear, scheme == .dark ? .white : .indigo, .clear],
                                           startPoint: .leading, endPoint: .trailing)
                                .offset(x: geometry.size.width * (phase * 3.0 - 1.7))
                        }
                        .mask(Text(title).font(.subheadline.weight(.medium)))
                    }
                }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityIdentifier("replyThinking")
    }
}

/// One fixed tap target. A draft can never replace the stop action during generation.
struct ComposerAction: View {
    let stopping: Bool
    let enabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                if stopping {
                    Circle().fill(Color(.systemGray4))
                    RoundedRectangle(cornerRadius: 1.8)
                        .fill(.primary).frame(width: 12, height: 12)
                } else {
                    Image(systemName: "arrow.up.circle.fill")
                        .resizable().scaledToFit()
                        .foregroundStyle(enabled ? Color.indigo : Color(.systemGray3))
                }
            }
            .frame(width: 36, height: 36)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel(stopping ? "取消任务" : "发送")
        .accessibilityHint(stopping ? "停止当前回复，保留输入框中的草稿" : "")
    }
}

struct ReplyFooter: View {
    let reply: String
    var summary = ""
    var job: LocatedJob? = nil
    let canRegenerate: Bool
    let regenerate: () -> Void
    @State private var copied = false

    var body: some View {
        HStack(spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    .accessibilityHidden(true)
                Text("已完成")
                if !summary.isEmpty {
                    ViewThatFits(in: .horizontal) {
                        Text("· \(summary)").fixedSize()
                        Color.clear.frame(width: 0, height: 0)
                    }
                }
            }
            .font(.caption)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(["已完成", summary].filter { !$0.isEmpty }.joined(separator: "，"))
            .accessibilityIdentifier("replyComplete")
            Spacer(minLength: 0)
            Button {
                UIPasteboard.general.string = reply
                copied = true
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .foregroundStyle(copied ? Color.green : Color.secondary)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .disabled(reply.isEmpty)
            .accessibilityLabel(copied ? "已复制" : "复制")
            .accessibilityIdentifier("copyReply")
            .sensoryFeedback(.success, trigger: copied) { _, current in current }
            .task(id: copied) {
                guard copied else { return }
                do { try await Task.sleep(for: .seconds(1.8)) } catch { return }
                copied = false
            }
            if let job { ReplyExportButton(job: job, compact: true) }
            Button(action: regenerate) {
                Image(systemName: "arrow.clockwise")
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .disabled(!canRegenerate)
            .accessibilityLabel("重新生成")
            .accessibilityIdentifier("regenerateReply")
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .font(.body)
    }
}
