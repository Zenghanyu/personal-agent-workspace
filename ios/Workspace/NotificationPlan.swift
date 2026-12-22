import Foundation
import UserNotifications

struct WorkspaceNotice: Equatable, Sendable {
    let route: RequestRoute
    let title: String
    let source: String
    let expires: Double?
    private let desktop: Bool

    init(_ request: RequestSummary) {
        route = request.id
        if request.id.kind == .job { title = "助手等你确认任务" }
        else { title = request.question ? "助手有问题想问你" : "助手需要你的授权" }
        source = request.context
        expires = request.expires
        desktop = request.desktop
    }

    init(route: RequestRoute, title: String, source: String) {
        self.route = route
        self.title = title
        self.source = source
        expires = nil
        desktop = false
    }

    var isRequest: Bool { route.kind == .review || route.kind == .job }

    func reminderDelay(now: Double) -> TimeInterval? {
        guard isRequest else { return nil }
        let remaining = (expires ?? (now + 120)) - now
        // A foreground-only desktop bridge hands the request back after 15 seconds without a poll.
        if desktop { return remaining > 15 ? 5 : nil }
        return remaining > 30 ? min(45, remaining / 2) : nil
    }

    func notification(showSource: Bool, delay: TimeInterval? = nil) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = delay == nil ? title : "还有一条请求等你处理"
        let action = isRequest ? "打开助手查看并处理" : "点按查看详情"
        content.body = showSource ? String(source.prefix(120)) + "\n" + action : action
        content.threadIdentifier = "workspace." + route.client
        content.userInfo = route.userInfo
        content.sound = .default
        // There are deliberately no actions that grant access from the lock screen.
        let trigger = delay.map { UNTimeIntervalNotificationTrigger(timeInterval: $0, repeats: false) }
        return UNNotificationRequest(identifier: route.key + (delay == nil ? "" : ".reminder"),
                                     content: content, trigger: trigger)
    }
}

/// Contains no conversation, approval body, answers, authorization token or device names.
struct NoticeLedger: Codable, Equatable {
    private(set) var announced: [String] = []
    private(set) var reminders: [String] = []
    private(set) var activeJobs = Set<String>()

    mutating func mark(_ route: RequestRoute, reminder: Bool = false) {
        if reminder {
            guard !reminders.contains(route.key) else { return }
            reminders = Array((reminders + [route.key]).suffix(256))
        } else {
            guard !announced.contains(route.key) else { return }
            announced = Array((announced + [route.key]).suffix(512))
        }
    }

    mutating func reconcile(_ snapshot: NoticeSnapshot, includeResults: Bool, includeOffline: Bool) -> [WorkspaceNotice] {
        let clients = snapshot.clients
        let belongs: (String) -> Bool = { key in
            guard let route = RequestRoute(key: key), clients.contains(route.client) else { return false }
            if route.kind == .device { return snapshot.offline.contains { $0.route == route } }
            return true
        }
        announced = announced.filter(belongs)
        reminders = reminders.filter(belongs)
        var notices = snapshot.requests
        for item in snapshot.jobs {
            if item.active {
                activeJobs.insert(item.notice.route.key)
            } else if activeJobs.remove(item.notice.route.key) != nil, includeResults, item.notify {
                notices.append(item.notice)
            }
        }
        activeJobs = activeJobs.filter(belongs)
        if activeJobs.count > 512 { activeJobs = Set(snapshot.jobs.filter(\.active).prefix(512).map(\.notice.route.key)) }
        if includeOffline { notices += snapshot.offline }
        notices += snapshot.deliveries
        return notices.filter { !announced.contains($0.route.key) }
    }
}

struct NoticeSnapshot: Equatable {
    struct Job: Equatable {
        let active: Bool
        let notify: Bool
        let notice: WorkspaceNotice
    }
    let clients: Set<String>
    let checkedReviews: Set<String>
    let checkedJobs: Set<String>
    let requests: [WorkspaceNotice]
    let offline: [WorkspaceNotice]
    let jobs: [Job]
    var deliveries: [WorkspaceNotice] = []
    var fileClients: Set<String> = []

    func hasEnded(_ route: RequestRoute) -> Bool {
        guard clients.contains(route.client) else { return true }
        switch route.kind {
        case .device: return !offline.contains(where: { $0.route == route })
        case .result, .plan: return false
        case .delivery: return !fileClients.contains(route.client)
        case .review: guard checkedReviews.contains(route.client) else { return false }
        case .job: guard checkedJobs.contains(route.client) else { return false }
        }
        return !requests.contains { $0.route == route }
    }
}

extension Fleet {
    var noticeSnapshot: NoticeSnapshot {
        NoticeSnapshot(clients: Set(devices.map(\.client)),
            checkedReviews: Set(devices.filter { device in
                guard let status = online[device.id] else { return false }
                return reviewItems[device.id] != nil || Set(status.grants).isDisjoint(with: ["review", "resume"])
            }.map(\.client)),
            checkedJobs: Set(devices.filter { online[$0.id] != nil && history[$0.id] != nil }.map(\.client)),
            requests: requests.map(WorkspaceNotice.init),
            offline: devices.filter { unavailable.contains($0.client) }.map { device in
                WorkspaceNotice(route: .init(client: device.client, kind: .device, id: device.id),
                                title: "设备连续两次未能连接", source: device.name)
            },
            jobs: jobs.map { work in
                let item = work.item
                let route = RequestRoute(client: work.device.client, kind: .result, id: item.id)
                return NoticeSnapshot.Job(active: item.active, notify: ["completed", "failed", "interrupted"].contains(item.state),
                    notice: WorkspaceNotice(route: route, title: "助手任务" + item.title,
                        source: work.device.name + " · " + (item.project ?? "助手对话")))
            },
            deliveries: fileNotificationsEnabled ? devices.compactMap { arrivals[$0.client] } : [],
            fileClients: Set(devices.filter { canReadFiles($0) }.map(\.client)))
    }

    func openNotice(_ route: RequestRoute) {
        openedDelivery = nil
        guard let device = devices.first(where: { $0.client == route.client }) else {
            selection = 0
            request = nil
            receipt = .unavailable("通知对应的设备已解除配对")
            return
        }
        if route.kind == .plan {
            guard device.role == "host", device.grants.contains("chat") else {
                selection = 0
                request = nil
                receipt = .unavailable("原协作主机已不可用，请核对设备配对和对话权限。")
                return
            }
            request = nil
            alertedDevice = nil
            showPlan(on: device, id: route.id, uncertain: false, fromNotice: true)
        } else if route.kind == .delivery {
            guard canReadFiles(device) else {
                selection = 0
                request = nil
                receipt = .unavailable("当前配对没有文件读取权限")
                return
            }
            request = nil
            alertedDevice = nil
            selection = 2
            openedDelivery = route
        } else if route.kind == .device {
            guard device.id == route.id else { return }
            selection = 1
            alertedDevice = device
        } else {
            alertedDevice = nil
            selection = 0
            request = route
        }
    }
}
