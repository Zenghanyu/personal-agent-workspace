import SwiftUI

/// Public plan and activity events only. Nodes that predate these fields still
/// supply the submission and start timestamps as part of the task itself.
struct TaskStep: Decodable, Equatable, Sendable {
    let kind: String
    let timestamp: Double
    var detail: String? = nil

    var label: String {
        switch kind {
        case "submitted": "收到请求"
        case "waiting": "等待确认"
        case "queued": "进入队列"
        case "chat": "交给 OpenClaw 处理"
        case "resume": "接续项目会话"
        case "plan": "工作计划"
        case "read": "读取资料"
        case "search": "查找资料"
        case "edit": "准备修改文件"
        case "command": "准备执行命令"
        case "tool": "调用工具"
        case "question": "向你提问"
        case "permission": "请求你的授权"
        case "approach": "处理思路"
        default: "任务进度"
        }
    }
}

extension WorkItem {
    func timeline(on device: String) -> [TaskStep] {
        var result = [TaskStep(kind: "submitted", timestamp: created, detail: device)]
        if state == "waiting" || state == "queued" {
            result.append(TaskStep(kind: state, timestamp: updated))
        }
        if let started {
            result.append(TaskStep(kind: action, timestamp: started, detail: project))
        }
        result += steps ?? []
        return result
    }
}

struct TaskTimeline: View {
    let item: WorkItem
    let device: String
    let cancel: () -> Void
    @State private var expanded: Bool?
    @Environment(\.accessibilityReduceMotion) private var reduced
    private var open: Bool { expanded ?? (item.active && item.state != "waiting") }
    private var working: Bool { item.state == "running" || item.state == "queued" }

    private var activityLabel: String {
        if item.state == "queued" { return "排队中" }
        if item.action == "resume" { return "执行中" }
        return item.result == nil ? "思考中" : "生成中"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Button {
                    withAnimation(reduced ? nil : .easeInOut(duration: 0.2)) { expanded = !open }
                } label: {
                    HStack(spacing: 6) {
                        if working {
                            ThinkingLine(title: activityLabel)
                                .fixedSize(horizontal: true, vertical: false)
                        } else {
                            Text(item.state == "completed" ? (open ? "收起过程" : "查看过程") : item.title)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(item.state == "completed" ? Color.secondary : item.tint)
                        }
                        Image(systemName: "chevron.right").font(.caption2.bold())
                            .rotationEffect(.degrees(open ? 90 : 0)).foregroundStyle(.secondary)
                    }
                    .frame(minHeight: 40).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("taskTimeline")
                .accessibilityValue(open ? "已展开" : "已收起")
                Spacer()
                if working { StopReplyButton(action: cancel) }
            }
            if open {
                let steps = item.timeline(on: device)
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(steps.indices, id: \.self) { index in
                        step(steps[index], last: index == steps.count - 1)
                    }
                }.padding(.bottom, 6)
            }
        }
    }

    private func step(_ step: TaskStep, last: Bool) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Color.clear.frame(width: 10)
                .overlay(alignment: .top) {
                    if !last {
                        Rectangle().fill(.quaternary).frame(width: 1).offset(y: 10)
                    }
                }
                .overlay(alignment: .top) {
                    Circle().fill(last ? Color.indigo : Color(.tertiaryLabel))
                        .frame(width: 7, height: 7).padding(.top, 6)
                }
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Text(step.label).font(.subheadline.weight(.medium))
                    Spacer()
                    Text(Date(timeIntervalSince1970: step.timestamp), format: .dateTime.hour().minute().second())
                        .font(.caption2.monospacedDigit()).foregroundStyle(.tertiary)
                }
                if let detail = step.detail, !detail.isEmpty {
                    Text(verbatim: detail).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true).lineSpacing(3).textSelection(.enabled)
                }
            }.padding(.bottom, last ? 2 : 14)
        }.fixedSize(horizontal: false, vertical: true)
    }
}
