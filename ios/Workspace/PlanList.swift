import SwiftUI

extension PlanRecord {
    var label: String {
        switch phase {
        case "draft": "未启动"
        case "linking" where waitingForPrevious: "等待前置计划"
        case "linking": waitingForTime ? "已预约" : "等待设备连接"
        case "running" where needsAttention: "有步骤等你处理"
        case "running" where waitingForIdle: "等待会话空闲"
        case "running": "执行中"
        case "paused": "已暂停"
        case "attention": "需要处理"
        case "cancelling": "正在取消"
        case "cancelled": "已取消"
        case "completed": "已完成"
        case "expired": "已到期"
        default: "状态未知"
        }
    }

    var tint: Color {
        if finished { return phase == "completed" ? .green : .secondary }
        if phase == "attention" || needsAttention { return .orange }
        return .indigo
    }

    var remaining: String {
        let deadline = Date(timeIntervalSince1970: expires).formatted(date: .abbreviated, time: .shortened)
        return finished ? Date(timeIntervalSince1970: created).formatted(date: .abbreviated, time: .shortened)
            : "有效至 " + deadline
    }
}

struct PlanProgress: View {
    let plan: PlanRecord
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(plan.title).font(.headline).lineLimit(2)
                Spacer(minLength: 12)
                Text(plan.label).font(.subheadline.weight(.medium)).foregroundStyle(plan.tint)
                    .accessibilityIdentifier("planStage")
            }
            ProgressView(value: Double(plan.completed), total: Double(plan.steps.count)).tint(plan.tint)
                .accessibilityLabel("已完成 \(plan.completed) 步，共 \(plan.steps.count) 步")
            if let previous = plan.previousTitle, let id = plan.afterPlan {
                Label("前置计划 · \(previous) · \(id.prefix(8))",
                      systemImage: plan.previousCompleted == true ? "checkmark.circle" : "link")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            if let startAt = plan.startAt, !plan.finished {
                Label("最早开始 " + Date(timeIntervalSince1970: Double(startAt))
                    .formatted(date: .abbreviated, time: .shortened), systemImage: "clock")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Text("\(plan.completed) / \(plan.steps.count) 步").monospacedDigit()
                Spacer()
                Text(plan.remaining)
            }.font(.caption).foregroundStyle(.secondary)
        }.padding(.vertical, 5)
    }
}

struct PlanList: View {
    @EnvironmentObject private var fleet: Fleet
    @Environment(\.scenePhase) private var phase
    @State private var records = [PlanRecord]()
    @State private var owner: String?
    @State private var loading = false
    @State private var issue: String?
    @State private var editing: Device?
    @State private var focused: String?
    @State private var refreshID = UUID()

    private var receipt: PlanReceipt? {
        guard let item = fleet.planReceipt, item.client == fleet.planBrowserHost?.client else { return nil }
        return item
    }
    private var current: [PlanRecord] { fleet.planBrowserHost?.client == owner ? records : [] }
    private var monitor: String {
        [phase == .active && fleet.selection == 3 && focused == nil ? "visible" : "hidden",
         fleet.planBrowserCoordinator?.client ?? "", receipt?.id ?? ""].joined(separator: "-")
    }

    var body: some View {
        List {
            if fleet.chatHosts.count > 1 || (fleet.host == nil && !fleet.chatHosts.isEmpty) {
                Menu {
                    ForEach(fleet.chatHosts) { device in
                        Button {
                            fleet.planReceipt = nil
                            fleet.planBrowserClient = device.client
                        } label: {
                            let label = device.name + " · " + device.pairedPhoneSuffix
                            if fleet.planBrowserHost?.client == device.client {
                                Label(label, systemImage: "checkmark")
                            } else { Text(label) }
                        }
                    }
                } label: {
                    LabeledContent("查看计划", value: fleet.planBrowserHost?.name ?? "选择主机")
                }.accessibilityIdentifier("planHostMenu")
            }
            if let host = fleet.planBrowserCoordinator, host.client == fleet.host?.client {
                Section {
                    Button { editing = host } label: {
                        Label("新建协作", systemImage: "plus.circle.fill").font(.body.weight(.medium))
                    }.accessibilityIdentifier("newPlan")
                } footer: {
                    Text("由 \(host.name) 协调。启动后，即使手机离线也能继续执行。")
                }
            } else if let host = fleet.planBrowserCoordinator {
                Section {
                    if let current = fleet.host {
                        Button("返回默认主机 · " + current.name) {
                            fleet.planReceipt = nil
                            fleet.planBrowserClient = nil
                        }
                    }
                } footer: {
                    Text("正在查看 \(host.name) 上的计划。新协作使用个人设置中的默认主机。")
                }
            } else if let host = fleet.planBrowserHost {
                Label(fleet.online[host.id] == nil ? "正在等待 \(host.name) 上线" : "请将智能体主机更新到支持协作的版本",
                      systemImage: "server.rack").foregroundStyle(.secondary)
            } else {
                Label(fleet.hosts.isEmpty ? "请先配对一台带 OpenClaw 的智能体主机。" : "请在个人设置里选择默认主机。",
                      systemImage: "server.rack")
            }
            if receipt?.uncertain == true {
                Label("启动回执未到，请下拉刷新并核对最新计划，避免重复提交。", systemImage: "wifi.exclamationmark")
                    .font(.callout).foregroundStyle(.orange)
            }
            if let issue { Text(issue).font(.callout).foregroundStyle(.orange) }
            if current.isEmpty {
                if loading { ProgressView("正在读取计划") }
                else if fleet.planBrowserCoordinator != nil && issue == nil {
                    ContentUnavailableView("暂无协作计划", systemImage: "arrow.triangle.branch",
                        description: Text("可以安排不同 Agent 同时工作，也可以让它们按顺序接力。"))
                }
            } else {
                group("进行中", current.filter { !$0.finished })
                group("已结束", current.filter(\.finished))
            }
        }
        .navigationDestination(item: $focused) { id in
            if let host = fleet.planBrowserHost, let plan = current.first(where: { $0.id == id }) {
                PlanDetails(host: host, plan: plan).id(host.client + id)
            } else { ContentUnavailableView("计划不可用", systemImage: "questionmark.folder") }
        }
        .sheet(item: $editing) { host in PlanEditor(host: host) }
        .onChange(of: fleet.planBrowserHost?.client) {
            focused = nil
            issue = nil
            loading = false
        }
        .onChange(of: receipt?.id) {
            if receipt?.fromNotice == true { focused = nil }
        }
        .refreshable { await fleet.refresh(waitForFiles: false); await refresh() }
        .task(id: monitor) {
            guard phase == .active, fleet.selection == 3, focused == nil, fleet.planBrowserCoordinator != nil else { return }
            while !Task.isCancelled {
                await refresh()
                if focused != nil { return }
                do { try await Task.sleep(for: .seconds(current.contains { !$0.finished } ? 6 : 20)) }
                catch { return }
            }
        }
    }

    @ViewBuilder private func group(_ name: String, _ plans: [PlanRecord]) -> some View {
        if !plans.isEmpty {
            Section(name) {
                ForEach(plans) { plan in
                    Button { focused = plan.id } label: {
                        HStack(spacing: 12) {
                            PlanProgress(plan: plan)
                            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityIdentifier("openPlan-" + plan.title)
                }
            }
        }
    }

    @MainActor private func refresh() async {
        guard let host = fleet.planBrowserCoordinator else { return }
        let generation = UUID()
        refreshID = generation
        loading = true
        defer { if generation == refreshID { loading = false } }
        do {
            if let receipt, receipt.fromNotice {
                // An old notification may refer to a plan outside the first page.
                let record = try await Node(host).plan(receipt.id)
                guard generation == refreshID, !Task.isCancelled, fleet.planBrowserCoordinator?.client == host.client,
                      self.receipt?.id == receipt.id else { return }
                records = [record] + current.filter { $0.id != record.id }
                owner = host.client
                issue = nil
                fleet.planReceipt = nil
                focused = record.id
                return
            }
            let response = try await Node(host).plans()
            guard generation == refreshID, !Task.isCancelled, fleet.planBrowserCoordinator?.client == host.client else { return }
            records = response
            owner = host.client
            issue = nil
            if let receipt, let plan = response.first(where: { $0.id == receipt.id }) {
                fleet.planReceipt = nil
                focused = plan.id
            }
        } catch {
            guard generation == refreshID, !Task.isCancelled, fleet.planBrowserCoordinator?.client == host.client else { return }
            if receipt?.fromNotice == true, case NodeError.response(404, _) = error {
                fleet.planReceipt = nil
                fleet.selection = 0
                fleet.receipt = .unavailable("原协作计划已不可用，可能已超过保留时间。")
            } else { issue = WorkFailure.describe(error) }
        }
    }
}
