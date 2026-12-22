import SwiftUI
import UserNotifications

@MainActor
final class WorkspaceNotifications: NSObject, ObservableObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    private let center = UNUserNotificationCenter.current()
    private let defaults = UserDefaults.standard
    private let ledgerKey = "workspace.noticeLedger.v1"
    private var presented = Set<String>()
    private lazy var ledger = defaults.data(forKey: ledgerKey).flatMap {
        try? JSONDecoder().decode(NoticeLedger.self, from: $0)
    } ?? NoticeLedger()

    @Published var opened: RequestRoute?
    @Published private(set) var permission: UNAuthorizationStatus = .notDetermined
    @Published private(set) var enabled = UserDefaults.standard.bool(forKey: "workspace.notify")
    @Published private(set) var ready = false
    @Published private(set) var failure: String?
    @Published private(set) var pushToken: String?
    @Published private(set) var registrationProblem: String?
    @Published var subscriptions: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "workspace.remoteClients") ?? []) {
        didSet { defaults.set(Array(subscriptions), forKey: "workspace.remoteClients") }
    }
    @Published private(set) var registered: Set<String> = []
    @Published private(set) var failed: Set<String> = []
    private var registering = false
    private var badge: Int?

    var allowed: Bool { [.authorized, .provisional, .ephemeral].contains(permission) }
    var active: Bool { ready && enabled && allowed }

    static var environment: String? {
        #if WORKSPACE_APNS
        #if WORKSPACE_PRODUCTION_PUSH
        return "production"
        #else
        return "development"
        #endif
        #else
        return nil
        #endif
    }

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        center.delegate = self
        return true
    }

    func refresh() async {
        let settings = await center.notificationSettings()
        permission = settings.authorizationStatus
        ready = true
        if !active { await clear() }
    }

    func setEnabled(_ value: Bool) async {
        failure = nil
        if value {
            do {
                let accepted = try await center.requestAuthorization(options: [.alert, .sound, .badge])
                enabled = accepted
            } catch {
                failure = "未能开启系统通知，请稍后再试。"
                enabled = false
            }
        } else {
            enabled = false
        }
        defaults.set(enabled, forKey: "workspace.notify")
        await refresh()
    }

    private func save() {
        defaults.set(try? JSONEncoder().encode(ledger), forKey: ledgerKey)
    }

    private func clear() async {
        guard ready else { return }
        center.removeAllPendingNotificationRequests()
        center.removeAllDeliveredNotifications()
        if badge != 0 {
            badge = 0
            try? await center.setBadgeCount(0)
        }
        ledger = NoticeLedger()
        presented.removeAll()
        save()
    }

    func synchronize(_ snapshot: NoticeSnapshot, showSource: Bool, results: Bool, offline: Bool) async {
        guard active else { return }
        let delivered = await center.deliveredNotifications()
        let pending = await center.pendingNotificationRequests()
        guard active, !Task.isCancelled else { return }
        center.removePendingNotificationRequests(withIdentifiers: pending.filter {
            $0.identifier.hasSuffix(".reminder")
        }.map(\.identifier))
        var remove: [String] = []
        for item in delivered {
            let request = item.request
            guard let key = request.content.userInfo["workspace"] as? String,
                  let route = RequestRoute(key: key) else { continue }
            if snapshot.hasEnded(route) { remove.append(request.identifier) }
            else {
                ledger.mark(route)
                if request.identifier.hasSuffix(".reminder") { ledger.mark(route, reminder: true) }
            }
        }
        center.removeDeliveredNotifications(withIdentifiers: remove)
        let next = ledger.reconcile(snapshot, includeResults: results, includeOffline: offline)
        presented = presented.intersection(ledger.announced)
        // Reserve identifiers before awaiting a system callback so an overlapping refresh cannot repeat them.
        for event in next { ledger.mark(event.route) }
        save()
        for event in next {
            guard active else { return }
            do { try await center.add(event.notification(showSource: showSource)) }
            catch { failure = "有一条提醒未能送达，请在助手页查看。" }
        }
        if active, !Task.isCancelled, badge != snapshot.requests.count {
            badge = snapshot.requests.count
            try? await center.setBadgeCount(snapshot.requests.count)
        }
    }

    func remindLater(_ snapshot: NoticeSnapshot, showSource: Bool) async {
        guard active else { return }
        let now = Date().timeIntervalSince1970
        for event in snapshot.requests.prefix(8) {
            guard active, !Task.isCancelled else { return }
            guard let delay = event.reminderDelay(now: now), !ledger.reminders.contains(event.route.key) else { continue }
            try? await center.add(event.notification(showSource: showSource, delay: delay))
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completion: @escaping (UNNotificationPresentationOptions) -> Void) {
        let key = notification.request.content.userInfo["workspace"] as? String
        Task { @MainActor in
            guard let key, let route = RequestRoute(key: key) else { completion([]); return }
            completion(present(route))
        }
    }

    private func present(_ route: RequestRoute) -> UNNotificationPresentationOptions {
        guard enabled, presented.insert(route.key).inserted else { return [] }
        ledger.mark(route)
        save()
        return [.banner, .sound, .list]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completion: @escaping () -> Void) {
        let isTap = response.actionIdentifier == UNNotificationDefaultActionIdentifier
        let key = response.notification.request.content.userInfo["workspace"] as? String
        let reminder = response.notification.request.identifier.hasSuffix(".reminder")
        // UIKit may commit the restored scene from this callback. Finish on the main actor even on rejection.
        Task { @MainActor in
            defer { completion() }
            guard isTap, let key, let route = RequestRoute(key: key) else { return }
            select(route, reminder: reminder)
        }
    }

    func openBark(_ route: RequestRoute) {
        // A Bark tap can race the first foreground poll. Suppress both queued and future local duplicates.
        presented.insert(route.key)
        center.removePendingNotificationRequests(withIdentifiers: [route.key, route.key + ".reminder"])
        center.removeDeliveredNotifications(withIdentifiers: [route.key, route.key + ".reminder"])
        select(route, reminder: false)
    }

    private func select(_ route: RequestRoute, reminder: Bool) {
        ledger.mark(route)
        if reminder { ledger.mark(route, reminder: true) }
        save()
        opened = route
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken data: Data) {
        registering = false
        registrationProblem = nil
        let updated = data.map { String(format: "%02x", $0) }.joined()
        if updated != pushToken { registered.removeAll() }
        pushToken = updated
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        registering = false
        registrationProblem = "Apple 推送注册失败。请核对签名和网络，重新打开 App 后重试。"
    }

    func synchronizePush(_ nodes: [PushNode]) async {
        guard ready else { return }
        let paired = Set(nodes.map(\.device.client))
        if !subscriptions.isSubset(of: paired) { subscriptions.formIntersection(paired) }
        if Self.environment != nil && active && !subscriptions.isEmpty && pushToken == nil && !registering {
            registering = true
            UIApplication.shared.registerForRemoteNotifications()
        }
        for node in nodes {
            if Task.isCancelled { return }
            guard let environment = node.environment else { continue }
            let client = node.device.client
            do {
                if active && subscriptions.contains(client), environment == Self.environment {
                    guard let pushToken else { continue }
                    struct Receipt: Decodable { let registered: Bool }
                    let reply: Receipt = try await Node(node.device).post("notifications",
                        ["token": pushToken, "environment": environment])
                    guard reply.registered else { throw NodeError.reply }
                    registered.insert(client)
                } else if node.subscribed || registered.contains(client) {
                    try await Node(node.device).delete("notifications")
                    registered.remove(client)
                }
                failed.remove(client)
            } catch {
                if !Task.isCancelled { failed.insert(client) }
            }
        }
    }
}

struct PushNode: Equatable {
    let device: Device
    let environment: String?
    let subscribed: Bool
}

extension Fleet {
    var pushNodes: [PushNode] {
        devices.map { PushNode(device: $0, environment: online[$0.id]?.pushEnvironment,
                              subscribed: online[$0.id]?.pushSubscribed == true) }
    }
}

private struct NoticeChange: Equatable {
    let phase: ScenePhase
    let active, source, results, offline, remind: Bool
    let snapshot: NoticeSnapshot
}

private struct SubscriptionChange: Equatable {
    let phase: ScenePhase
    let ready, active: Bool
    let token: String?
    let optIn: Set<String>
    let nodes: [PushNode]
}

struct NoticeObserver: ViewModifier {
    @EnvironmentObject private var fleet: Fleet
    @EnvironmentObject private var notifications: WorkspaceNotifications
    @Environment(\.scenePhase) private var phase
    @AppStorage("workspace.notifySource") private var source = false
    @AppStorage("workspace.notifyResults") private var results = true
    @AppStorage("workspace.notifyOffline") private var offline = true
    @AppStorage("workspace.notifyReminder") private var remind = false

    func body(content: Content) -> some View {
        let event = NoticeChange(phase: phase, active: notifications.active, source: source, results: results,
                                 offline: offline, remind: remind, snapshot: fleet.noticeSnapshot)
        let subscription = SubscriptionChange(phase: phase, ready: notifications.ready,
            active: notifications.active, token: notifications.pushToken,
            optIn: notifications.subscriptions, nodes: fleet.pushNodes)
        content
            .onChange(of: notifications.opened, initial: true) {
                if let route = notifications.opened {
                    notifications.opened = nil
                    fleet.openNotice(route)
                }
            }
            .task(id: phase) {
                if phase == .active { await notifications.refresh() }
            }
            .task(id: event) {
                guard event.active else { return }
                if phase == .active {
                    await notifications.synchronize(event.snapshot, showSource: source, results: results, offline: offline)
                } else if phase == .background && remind {
                    await notifications.remindLater(event.snapshot, showSource: source)
                }
            }
            .task(id: subscription) {
                guard phase == .active && subscription.ready else { return }
                repeat {
                    await notifications.synchronizePush(subscription.nodes)
                    if subscription.optIn.isEmpty && notifications.failed.isEmpty { return }
                    let delay = notifications.failed.isEmpty ? 12 * 3600 : 60
                    do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                } while !Task.isCancelled
            }
    }
}
