import SwiftUI

private struct HostBinding: Codable, Equatable {
    let id, client: String
    let address: NodeAddress

    init(_ device: Device) {
        id = device.id
        client = device.client
        address = device.address
    }
}

@MainActor
final class Fleet: ObservableObject {
    @Published private(set) var devices: [Device] = []
    @Published private(set) var online: [String: DeviceStatus] = [:]
    @Published private(set) var errors: [String: String] = [:]
    @Published var pairing = false
    @Published var selection = 0
    @Published var displaySessions = false
    @Published private(set) var executionRules = ExecutionRules()
    @Published var activityTab = 0
    @Published var planReceipt: PlanReceipt?
    @Published var planBrowserClient: String?
    @Published var request: RequestRoute?
    @Published var receipt: AssistantReceipt?
    @Published var alertedDevice: Device?
    @Published var openedDelivery: RequestRoute?
    @Published var deliveries: [String: DeliveryCatalog] = [:]
    @Published var arrivals: [String: WorkspaceNotice] = [:]
    @Published var fileIssues: [String: String] = [:]
    var fileReads: [String: Task<Bool, Never>] = [:]
    var blockedFiles = Set<String>()
    var nextFileCheck: [String: Date] = [:]
    var fileNotificationsEnabled: Bool {
        defaults.bool(forKey: "workspace.notify") && defaults.bool(forKey: "workspace.notifyFiles")
    }
    @Published var barkMessage: String?
    @Published var barkVerifying = false
    @Published var barkRegistration: Task<Void, Never>?
    @Published private var barkTickets: [String: BarkTicket] = [:]
    @Published private(set) var unavailable = Set<String>()
    private var consecutiveErrors: [String: Int] = [:]
    @Published private(set) var reviewItems: [String: [AgentReview]] = [:]
    private var reviewGeneration: [String: Int] = [:]
    @Published private(set) var catalogs: [String: SessionCatalog] = [:]
    @Published private(set) var sessionMarks = SessionMarks()
    @Published private(set) var history: [String: [WorkItem]] = [:]
    @Published private(set) var jobUpdates: [RequestRoute: JobUpdate] = [:]
    @Published var conversation = Conversation() {
        didSet { defaults.set(try? JSONEncoder().encode(conversation), forKey: "workspace.currentThread") }
    }

    private let defaults: UserDefaults
    private var refreshing = Set<String>()
    private var statusSequence: UInt64 = 0
    private var appliedStatus: [String: UInt64] = [:]
    private var polls: [String: PollWake] = [:]
    private static let key = "workspace.pairedDevices.v1"
    private static let hostKey = "workspace.assistantHost.v1"
    @Published private var preferredHost: HostBinding?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: "workspace.executionRules"),
           let stored = try? JSONDecoder().decode(ExecutionRules.self, from: data) {
            executionRules = stored
        }
        if let data = defaults.data(forKey: "workspace.bark.pending"),
           let tickets = try? JSONDecoder().decode([String: BarkTicket].self, from: data) {
            barkTickets = tickets.filter { $0.value.valid }
        }
        if let data = defaults.data(forKey: Self.key),
           let saved = try? JSONDecoder().decode([Device].self, from: data) {
            devices = Device.labeled(saved)
        }
        if let data = defaults.data(forKey: SessionMarks.key),
           let marks = try? JSONDecoder().decode(SessionMarks.self, from: data) {
            sessionMarks = marks
            editMarks { $0.retain(devices) }
        }
        if let data = defaults.data(forKey: Self.hostKey) {
            preferredHost = try? JSONDecoder().decode(HostBinding.self, from: data)
        }
        rememberFirstHost()
        if let data = defaults.data(forKey: "workspace.currentThread"),
           let last = try? JSONDecoder().decode(Conversation.self, from: data),
           devices.contains(where: { $0.id == last.deviceID && last.canRead(with: $0.grants) }) {
            conversation = last
        }
    }

    var hosts: [Device] { devices.filter { $0.role == "host" } }
    var chatHosts: [Device] { hosts.filter { $0.grants.contains("chat") } }
    var host: Device? { chatHosts.first { HostBinding($0) == preferredHost } }

    // Upgrade existing phones once, using the same host as before. Losing a
    // grant, losing connectivity or reordering devices must never move a chat.
    private func rememberFirstHost() {
        guard defaults.object(forKey: Self.hostKey) == nil, let first = chatHosts.first else { return }
        storeHost(first)
    }

    private func storeHost(_ device: Device) {
        let binding = HostBinding(device)
        guard let data = try? JSONEncoder().encode(binding) else { return }
        defaults.set(data, forKey: Self.hostKey)
        preferredHost = binding
    }

    func chooseHost(_ candidate: Device) async throws {
        let binding = HostBinding(candidate)
        guard chatHosts.contains(where: { HostBinding($0) == binding }) else { throw NodeError.forbidden }
        let previous = preferredHost
        try await verifyConnection(to: candidate)
        try Task.checkCancellation()
        guard previous == preferredHost, let current = chatHosts.first(where: { HostBinding($0) == binding }),
              let status = online[current.id], status.role == "host", status.grants.contains("chat")
        else { throw NodeError.grantsChanged }
        storeHost(current)
        if planReceipt == nil { planBrowserClient = nil }
    }

    func changeRules(for device: Device, _ edit: (inout ExecutionRules) -> Void) {
        guard devices.contains(where: { $0.id == device.id && $0.client == device.client }) else { return }
        var value = executionRules
        edit(&value)
        guard let data = try? JSONEncoder().encode(value) else { return }
        defaults.set(data, forKey: "workspace.executionRules")
        executionRules = value
    }

    func barkTicket(for device: Device) -> BarkTicket? {
        guard let value = barkTickets[device.client], value.valid else { return nil }
        return value
    }

    func setBarkTicket(_ value: BarkTicket?, for device: Device) {
        barkTickets[device.client] = value
        defaults.set(try? JSONEncoder().encode(barkTickets), forKey: "workspace.bark.pending")
    }

    private func save(_ value: [Device]) {
        devices = Device.labeled(value)
        editMarks { $0.retain(devices) }
        defaults.set(try? JSONEncoder().encode(devices), forKey: Self.key)
        rememberFirstHost()
    }

    private func editMarks(_ update: (inout SessionMarks) -> Void) {
        var next = sessionMarks
        update(&next)
        guard next != sessionMarks else { return }
        sessionMarks = next
        if next.isEmpty { defaults.removeObject(forKey: SessionMarks.key) }
        else { defaults.set(try? JSONEncoder().encode(next), forKey: SessionMarks.key) }
    }

    func canMark(_ source: LocatedSession) -> Bool {
        guard let status = online[source.device.id], status.grants.contains("sessions"),
              status.projects.contains(source.session.project),
              devices.contains(where: { $0.samePairing(as: source.device) && $0.grants.contains("sessions") })
        else { return false }
        return catalogs[source.device.id]?.sessions.contains {
            $0.ref == source.id && $0.project == source.session.project && $0.tool == source.session.tool
        } == true
    }

    func updateMark(_ source: LocatedSession, _ update: (inout SessionMark) -> Void) {
        guard canMark(source) else { return }
        editMarks { update(&$0[source]) }
    }

    private func closeInaccessibleConversation(on device: Device, grants: [String]) {
        guard conversation.deviceID == device.id, !conversation.canRead(with: grants) else { return }
        conversation = Conversation()
    }

    func aliasIssue(_ value: String, for device: Device) -> String? {
        guard devices.contains(where: { $0.samePairing(as: device) }) else { return "配对已变更，请重新打开设备详情。" }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return value.allSatisfy(\.isWhitespace) ? nil : "请去掉不可见的字符。"
        }
        guard trimmed.count <= 32, trimmed.utf8.count <= 128 else { return "别名最多 32 个字符。" }
        guard trimmed.unicodeScalars.allSatisfy({ !$0.properties.isBidiControl && $0.properties.generalCategory != .control }),
              trimmed.unicodeScalars.contains(where: { !$0.properties.isWhitespace && !$0.properties.isDefaultIgnorableCodePoint }),
              trimmed.rangeOfCharacter(from: .newlines) == nil,
              trimmed.rangeOfCharacter(from: CharacterSet(charactersIn: "，。,\"“”")) == nil else {
            return "请去掉换行、控制字符、逗号、中文句号或双引号。"
        }
        let key = Device.nameKey(trimmed)
        if ["主电脑", "主设备", "副设备", "智能体主机"].contains(key) { return "请避开设备角色名称。" }
        if devices.contains(where: { other in
            !other.samePairing(as: device) &&
                (other.searchNames + [other.alias ?? ""]).contains { Device.nameKey($0) == key }
        }) { return "这个名字已对应其他设备，请换一个。" }
        return nil
    }

    @discardableResult func rename(_ device: Device, to value: String) -> Bool {
        guard aliasIssue(value, for: device) == nil,
              let index = devices.firstIndex(where: { $0.samePairing(as: device) }) else { return false }
        var updated = devices
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        updated[index].alias = text.isEmpty || text == device.pairingName ? nil : text
        save(updated)
        return true
    }

    func categorize(_ device: Device, group: String, tags: String) {
        guard let index = devices.firstIndex(where: { $0.samePairing(as: device) }) else { return }
        var updated = devices
        updated[index].group = String(group.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
        updated[index].tags = tags.split(whereSeparator: { ",， ".contains($0) }).prefix(10).map { String($0.prefix(24)) }
        save(updated)
    }

    func pairingIssue(_ address: NodeAddress) -> NodeError? {
        if devices.contains(where: { $0.address == address }) { return .duplicate }
        if devices.contains(where: { $0.address.endpoint == address.endpoint }) { return .endpointConflict }
        return nil
    }

    func conflictingDevices(for device: Device) -> [Device] {
        devices.filter {
            $0.address.endpoint == device.address.endpoint && $0.address.pin != device.address.pin
        }
    }

    func pair(_ invite: Invitation) async throws {
        if let error = pairingIssue(invite.address) { throw error }
        let (device, token, status) = try await Node.enroll(invite, name: UIDevice.current.model)
        do {
            if let error = pairingIssue(device.address) { throw error }
            guard !devices.contains(where: { $0.id == device.id }) else { throw NodeError.duplicate }
            try device.credential.save(token)
        } catch {
            try? await Node(device.address, token: token).delete("pair")
            throw error
        }
        save(devices + [device])
        online[device.id] = status
        await refresh(device)
    }

    func unpair(_ device: Device, localOnly: Bool = false) async throws {
        guard devices.contains(where: { $0.samePairing(as: device) }) else { throw NodeError.identity }
        if !localOnly {
            do { try await Node(device).delete("pair") }
            catch NodeError.unauthorized { /* Already revoked on the computer. */ }
        }
        guard devices.contains(where: { $0.samePairing(as: device) }) else { return }
        try device.credential.remove()
        defaults.removeObject(forKey: DesktopConnection.key(for: device))
        changeRules(for: device) { $0.forget(device.client) }
        setBarkTicket(nil, for: device)
        Node.forgetConnections(to: device.address)
        save(devices.filter { !$0.samePairing(as: device) })
        if device.role == "host", hosts.isEmpty {
            preferredHost = nil
            defaults.removeObject(forKey: Self.hostKey)
        }
        online.removeValue(forKey: device.id)
        errors.removeValue(forKey: device.id)
        catalogs.removeValue(forKey: device.id)
        history.removeValue(forKey: device.id)
        jobUpdates = jobUpdates.filter { $0.key.client != device.client }
        reviewItems.removeValue(forKey: device.id)
        reviewGeneration.removeValue(forKey: device.client)
        appliedStatus.removeValue(forKey: device.client)
        if request?.client == device.client { request = nil }
        if planReceipt?.client == device.client { planReceipt = nil }
        if planBrowserClient == device.client { planBrowserClient = nil }
        unavailable.remove(device.client)
        consecutiveErrors.removeValue(forKey: device.client)
        polls.removeValue(forKey: device.client)?.request()
        if alertedDevice?.id == device.id { alertedDevice = nil }
        if conversation.deviceID == device.id { conversation = Conversation() }
        // Clear device-wide state before suspension. A newly enrolled phone
        // on the same computer may appear while its old file cache is removed.
        await invalidateFiles(device)
        blockedFiles.remove(device.client)
    }

    func refresh(waitForFiles: Bool = true) async {
        await withTaskGroup(of: Void.self) { group in
            for device in devices {
                group.addTask { await self.refresh(device, waitForFiles: waitForFiles) }
            }
        }
    }

    // A notification can verify a pairing while its periodic status request
    // is in flight. Only a newer result for that same pairing supersedes it.
    private func nextStatusRead() -> UInt64 {
        statusSequence += 1
        return statusSequence
    }

    private func accept(_ status: DeviceStatus, for device: Device, order: UInt64) async throws {
        try Task.checkCancellation()
        guard status.id == device.id, status.version == 1,
              let index = devices.firstIndex(where: { $0.client == device.client && $0.id == device.id })
        else { throw NodeError.identity }
        guard order > appliedStatus[device.client, default: 0] else {
            guard online[device.id] != nil else { throw NodeError.offline }
            return
        }
        appliedStatus[device.client] = order
        let previous = devices[index]
        if let catalog = catalogs[device.id],
           catalog.sessions.contains(where: { !status.projects.contains($0.project) }) {
            catalogs.removeValue(forKey: device.id)
        }
        editMarks { $0.restrict(device, to: status.grants.contains("sessions") ? status.projects : []) }
        online[device.id] = status
        closeInaccessibleConversation(on: device, grants: status.grants)
        consecutiveErrors[device.client] = 0
        if unavailable.contains(device.client) { unavailable.remove(device.client) }
        errors.removeValue(forKey: device.id)
        if status.grants != previous.grants {
            var updated = devices
            updated[index].grants = status.grants
            let removed = Set(previous.grants).subtracting(status.grants)
            if removed.contains("chat") {
                if planReceipt?.client == device.client { planReceipt = nil }
                if planBrowserClient == device.client { planBrowserClient = nil }
            }
            if !removed.isDisjoint(with: ["sessions", "resume", "chat"]) {
                changeRules(for: device) { $0.revoked(removed, client: device.client) }
            }
            save(updated)
            reviewGeneration[device.client, default: 0] += 1
            reviewItems[device.id] = reviewItems[device.id]?.filter { $0.canRead(status.grants) }
            history[device.id] = history[device.id]?.filter { $0.readable(with: status.grants) }
            if !removed.isDisjoint(with: ["sessions", "resume", "replies"]) {
                catalogs.removeValue(forKey: device.id)
            }
        }
        if !canPollReviews(device) { reviewItems.removeValue(forKey: device.id) }
        if status.grants.contains("files") {
            if previous.hasTaskFileGrants && !status.hasTaskFileGrants {
                await invalidateFiles(previous)
                guard devices.contains(where: { $0.client == device.client && $0.grants.contains("files") })
                else { throw NodeError.forbidden }
            }
            blockedFiles.remove(device.client)
        } else if previous.grants.contains("files") || deliveries[device.client] != nil {
            await invalidateFiles(previous)
        }
    }

    func refresh(_ device: Device, waitForFiles: Bool = true) async {
        guard !Task.isCancelled, devices.contains(where: { $0.client == device.client }),
              refreshing.insert(device.client).inserted else { return }
        defer {
            refreshing.remove(device.client)
            if let poll = polls[device.client], poll.waitingForRead {
                poll.waitingForRead = false
                poll.request()
            }
        }
        let order = nextStatusRead()
        do {
            let node = try Node(device)
            let status = try await node.status()
            try await accept(status, for: device, order: order)
            guard appliedStatus[device.client] == order else { return }
            if status.grants.contains("sessions") {
                let list: SessionCatalog? = try? await node.get("sessions")
                guard !Task.isCancelled, devices.contains(where: { $0.client == device.client }),
                      online[device.id]?.grants == status.grants,
                      online[device.id]?.projects == status.projects else { return }
                catalogs[device.id] = list
            } else {
                catalogs.removeValue(forKey: device.id)
            }
            if let jobs = try? await node.jobs(), !Task.isCancelled,
               devices.contains(where: { $0.client == device.client }), let current = online[device.id] {
                if let past = history[device.id],
                   jobs.contains(where: { job in
                       job.publishedFiles && !past.contains { $0.id == job.id && $0.publishedFiles }
                   }) { nextFileCheck[device.client] = nil }
                let previous = history[device.id] ?? []
                history[device.id] = jobs.filter { $0.readable(with: current.grants) }.map { item in
                    if let known = previous.first(where: { $0.id == item.id }), !item.canFollow(known) { return known }
                    return item
                }
            }
            if !Task.isCancelled, let live = devices.first(where: { $0.client == device.client }), canReadFiles(live) {
                if waitForFiles { await synchronizeFiles(live) }
                else { Task { await synchronizeFiles(live) } }
            }
        } catch {
            await failedStatus(error, for: device, order: order)
        }
    }

    private func failedStatus(_ error: Error, for device: Device, order: UInt64) async {
        guard !Task.isCancelled, devices.contains(where: { $0.client == device.client }),
              order >= appliedStatus[device.client, default: 0] else { return }
        appliedStatus[device.client] = order
        online.removeValue(forKey: device.id)
        reviewGeneration[device.client, default: 0] += 1
        reviewItems.removeValue(forKey: device.id)
        if let failures = consecutiveErrors[device.client] {
            consecutiveErrors[device.client] = failures + 1
            if failures == 1 { unavailable.insert(device.client) }
        }
        errors[device.id] = error.localizedDescription
        nextFileCheck[device.client] = nil
        if case NodeError.unauthorized = error {
            editMarks { $0.restrict(device, to: []) }
            closeInaccessibleConversation(on: device, grants: [])
            catalogs.removeValue(forKey: device.id)
            history.removeValue(forKey: device.id)
            await invalidateFiles(device)
        }
    }

    func canPollReviews(_ device: Device) -> Bool {
        guard let status = online[device.id],
              devices.contains(where: { $0.id == device.id && $0.client == device.client }) else { return false }
        return status.grants.contains("review") ||
            (status.grants.contains("sessions") && status.grants.contains("resume"))
    }

    func refreshReviews(for device: Device) async {
        guard !Task.isCancelled, canPollReviews(device) else { return }
        let generation = (reviewGeneration[device.client] ?? 0) + 1
        reviewGeneration[device.client] = generation
        let latest = try? await Node(device).reviews()
        guard !Task.isCancelled, generation == reviewGeneration[device.client],
              canPollReviews(device), let current = online[device.id] else { return }
        let readable = latest?.filter { $0.canRead(current.grants) }
        if readable != reviewItems[device.id] { reviewItems[device.id] = readable }
    }

    func clearReview(_ entry: LocatedReview) {
        reviewGeneration[entry.device.client, default: 0] += 1
        reviewItems[entry.device.id]?.removeAll { $0.id == entry.review.id }
    }

    func verifyConnection(to device: Device) async throws {
        let order = nextStatusRead()
        do {
            let status = try await Node(device).status()
            try await accept(status, for: device, order: order)
        } catch NodeError.unauthorized {
            await failedStatus(NodeError.unauthorized, for: device, order: order)
            throw NodeError.unauthorized
        }
    }

    /// Refresh only the session lists a handoff needs. A failed read must not
    /// cause a fallback to an older session on another machine.
    func refreshForHandoff(_ targets: [Device]) async throws {
        try await withThrowingTaskGroup(of: (Device, SessionCatalog).self) { group in
            for device in targets where online[device.id] != nil && device.grants.contains("sessions") {
                group.addTask {
                    let list: SessionCatalog
                    do {
                        list = try await Node(device).get("sessions", query: [URLQueryItem(name: "fresh", value: "true")])
                    }
                    catch { throw WorkFailure(code: "session_scan_pending") }
                    return (device, list)
                }
            }
            for try await (device, list) in group {
                try Task.checkCancellation()
                guard devices.contains(where: { $0.id == device.id && $0.client == device.client &&
                        $0.address == device.address && $0.grants == device.grants }),
                      online[device.id]?.grants.contains("sessions") == true else {
                    throw WorkFailure(code: "session_changed")
                }
                catalogs[device.id] = list
            }
        }
    }

    func refreshReviews() async {
        await withTaskGroup(of: Void.self) { group in
            for device in devices {
                group.addTask { await self.refreshReviews(for: device) }
            }
        }
    }

    // Foreground project callbacks rely on a poll within 15 seconds. A stalled
    // sibling or a large session catalog must not hold up this heartbeat.
    func observeReviews(client: String) async {
        while !Task.isCancelled, let device = devices.first(where: { $0.client == client }), canPollReviews(device) {
            await refreshReviews(for: device)
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
        }
    }

    func pathRecovered() {
        for poll in polls.values { poll.request() }
    }

    func observe(client: String) async {
        let poll = PollWake()
        polls[client]?.request()
        polls[client] = poll
        defer { if polls[client] === poll { polls[client] = nil } }
        if let device = devices.first(where: { $0.client == client }), canReadFiles(device) {
            nextFileCheck[client] = nil
            await restoreFiles(device)
        }
        while !Task.isCancelled, polls[client] === poll, let device = devices.first(where: { $0.client == client }) {
            if refreshing.contains(client) {
                // A refresh from another view may have started before the new route was available.
                poll.waitingForRead = true
            } else {
                await refresh(device, waitForFiles: false)
            }
            guard polls[client] === poll else { return }
            let working = history[device.id]?.contains(where: \.active) == true ||
                catalogs[device.id]?.hasRecentWork(at: Date().timeIntervalSince1970) == true
            let delay = online[device.id] != nil && working ? 4 : 15
            await poll.wait(.seconds(delay))
        }
    }

    func record(_ item: WorkItem, on device: Device) {
        guard devices.contains(where: { $0.client == device.client && item.readable(with: $0.grants) }),
              online[device.id].map({ item.readable(with: $0.grants) }) != false else { return }
        if let current = history[device.id]?.first(where: { $0.id == item.id }), !item.canFollow(current) { return }
        if item.publishedFiles { nextFileCheck[device.client] = nil }
        history[device.id] = [item] + (history[device.id] ?? []).filter { $0.id != item.id }
    }

    func settled(_ route: RequestRoute, state: String) {
        if jobUpdates[route] == .uncertain || (jobUpdates[route] == .legacy && state != "waiting") {
            jobUpdates.removeValue(forKey: route)
        }
    }

    // The same task can be visible in the conversation, notification and plan at once.
    // Hold a single in-flight write across navigation. A missing receipt requires a GET.
    func send(_ control: JobControl, for job: LocatedJob) async -> WorkItem? {
        let route = job.requestRoute
        let device = job.device
        let item = job.item
        guard jobUpdates[route] == nil || jobUpdates[route] == .legacy,
              control.permits(item, legacyStop: jobUpdates[route] == .legacy),
              devices.contains(where: { $0.client == device.client && $0.id == device.id }),
              let status = online[device.id], item.readable(with: status.grants) else { return nil }
        if let known = history[device.id]?.first(where: { $0.id == item.id }),
           (!known.active || (item.state == "waiting" && known.state != "waiting")) {
            return nil
        }
        jobUpdates[route] = .sending
        do {
            let result = try await Node(device).control(control, for: item)
            guard jobUpdates[route] == .sending else { return nil }
            jobUpdates.removeValue(forKey: route)
            guard let status = online[device.id], result.readable(with: status.grants) else { return nil }
            if let known = history[device.id]?.first(where: { $0.id == item.id }), !result.canFollow(known) {
                return nil
            }
            record(result, on: device)
            return result
        } catch {
            guard jobUpdates[route] == .sending else { return nil }
            if case NodeError.response(let code, _) = error, control == .decline, [404, 405].contains(code) {
                jobUpdates[route] = .legacy
            } else {
                jobUpdates[route] = .uncertain
            }
            return nil
        }
    }
}

struct DeviceMark: View {
    let device: Device
    @EnvironmentObject private var fleet: Fleet

    var body: some View {
        Image(systemName: device.icon)
            .font(.title3.weight(.medium))
            .foregroundStyle(.tint).frame(width: 46, height: 46)
            .background(.tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 14))
            .overlay(alignment: .bottomTrailing) {
                Circle().fill(fleet.online[device.id] != nil ? Color.green : Color.secondary)
                    .frame(width: 11, height: 11).overlay(Circle().stroke(.background, lineWidth: 2))
            }
            .accessibilityHidden(true)
    }
}

struct DeviceReconnect: View {
    let device: Device
    @EnvironmentObject private var fleet: Fleet
    @State private var checking = false

    var body: some View {
        if let error = fleet.errors[device.id] {
            let conflicts = fleet.conflictingDevices(for: device)
            if !conflicts.isEmpty {
                let names = conflicts.map { $0.name + (fleet.online[$0.id] == nil ? "" : "（在线）") }
                Label("同一地址还有其他配对，证书不同。请核对「\(names.joined(separator: "、"))」和本机的指纹。", systemImage: "exclamationmark.shield")
                    .foregroundStyle(.orange).font(.callout)
                    .accessibilityIdentifier("addressConflict")
            }
            Text(error).font(.callout).foregroundStyle(.secondary)
            Button {
                guard !checking else { return }
                checking = true
                Task {
                    defer { checking = false }
                    await fleet.refresh(device, waitForFiles: false)
                }
            } label: {
                if checking { ProgressView().accessibilityLabel("正在核对设备") }
                else { Label("重新连接", systemImage: "arrow.clockwise") }
            }
            .disabled(checking)
            .accessibilityIdentifier("retryDeviceConnection")
        }
    }
}

struct DevicesPage: View {
    @EnvironmentObject private var fleet: Fleet
    @State private var search = ""
    private var filtered: [Device] {
        fleet.devices.filter { device in
            search.isEmpty || (device.searchNames + [device.group, device.label, device.platform] + device.tags)
                .joined(separator: " ").localizedCaseInsensitiveContains(search)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if !fleet.devices.isEmpty {
                    Section {
                        HStack(spacing: 10) {
                            Image(systemName: "point.3.connected.trianglepath.dotted")
                                .font(.title3).foregroundStyle(.tint)
                            Text("\(fleet.online.count) / \(fleet.devices.count) 台设备在线")
                                .font(.subheadline.weight(.medium))
                            Spacer()
                            Button("刷新", systemImage: "arrow.clockwise") {
                                Task { await fleet.refresh() }
                            }.labelStyle(.iconOnly)
                        }
                    }
                    ForEach(["primary", "host", "secondary"], id: \.self) { role in
                        let group = filtered.filter { $0.role == role }
                        if let first = group.first {
                            Section(first.label) {
                                ForEach(group) { device in
                                    NavigationLink {
                                        DevicePage(device: device)
                                    } label: {
                                        HStack(spacing: 14) {
                                            DeviceMark(device: device)
                                            VStack(alignment: .leading, spacing: 5) {
                                                Text(device.name).font(.headline)
                                                Text(subtitle(device)).font(.footnote).foregroundStyle(.secondary)
                                            }
                                        }.padding(.vertical, 5)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .overlay {
                if fleet.devices.isEmpty {
                    ContentUnavailableView {
                        Label("连接你的设备", systemImage: "laptopcomputer.and.iphone")
                    } description: {
                        Text("把工作电脑和 VPS 加入同一个 Tailscale 网络，再扫描设备端的配对码。")
                    } actions: {
                        Button("添加设备") { fleet.pairing = true }.buttonStyle(.borderedProminent)
                    }
                } else if filtered.isEmpty {
                    ContentUnavailableView.search(text: search)
                }
            }
            .navigationTitle("设备")
            .sheet(item: $fleet.alertedDevice) { device in
                NavigationStack {
                    DevicePage(device: device)
                        .toolbar { Button("关闭") { fleet.alertedDevice = nil } }
                }
            }
            .searchable(text: $search, prompt: "设备名、别名、分组或标签")
            .refreshable { await fleet.refresh() }
            .toolbar {
                Button("添加设备", systemImage: "plus") { fleet.pairing = true }
            }
        }
    }

    func subtitle(_ device: Device) -> String {
        let state = fleet.online[device.id] != nil ? "在线" : (fleet.errors[device.id] == nil ? "正在连接" : "离线")
        let conflict = fleet.online[device.id] == nil && !fleet.conflictingDevices(for: device).isEmpty
        return [state, conflict ? "同地址需核对" : "", device.platform == "Darwin" ? "macOS" : device.platform, device.group]
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

private struct PairingIdentity: View {
    let device: Device
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent("配对原名", value: device.pairingName)
                    if let alias = device.alias { LabeledContent("本机别名", value: alias) }
                    LabeledContent("连接地址", value: device.address.endpoint.replacingOccurrences(of: "https://", with: ""))
                    VStack(alignment: .leading, spacing: 6) {
                        Text("证书指纹")
                        Text(device.address.displayedFingerprint)
                            .font(.callout.monospaced()).textSelection(.enabled)
                            .accessibilityIdentifier("pairedFingerprint")
                    }
                    LabeledContent("手机标识末六位", value: device.pairedPhoneSuffix)
                        .accessibilityIdentifier("pairedPhoneSuffix")
                } footer: {
                    Text("来自这台 iPhone 保存的配对，离线也能查看。在电脑端的「已配对的手机」中核对末六位。")
                }
                Section("恢复原连接") {
                    if device.role == "host" || device.platform == "Linux" {
                        Text("请在原主机上用原来的数据目录和启动方式恢复 Workspace 服务。")
                    } else {
                        Text("电脑端找到原配置时点「连接服务」。如果以前用过其他数据目录，在电脑端第 7 版点「打开原节点目录」，选择原文件夹。")
                    }
                    Text("核对设备名、地址和指纹。若不一致，先停止操作，保留现有配对。")
                    Text("确认一致后启动原服务，回到设备详情点「重新连接」。")
                }
            }
            .navigationTitle("核对原配对").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("关闭") { dismiss() } }
        }
    }
}

private struct DeviceAliasEditor: View {
    let device: Device
    @EnvironmentObject private var fleet: Fleet
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var draft = ""
    private var issue: String? { fleet.aliasIssue(draft, for: device) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("配对原名", value: device.pairingName)
                    LabeledContent("手机标识末六位", value: device.pairedPhoneSuffix)
                }
                Section {
                    TextField("例如 香港节点", text: $draft)
                        .focused($focused).textInputAutocapitalization(.never)
                        .autocorrectionDisabled().submitLabel(.go).onSubmit(save)
                        .accessibilityIdentifier("deviceAliasInput")
                    if let issue { Text(issue).foregroundStyle(.red).font(.footnote) }
                    if !draft.isEmpty {
                        Button("恢复配对原名") { draft = "" }
                    }
                } header: {
                    Text("这台 iPhone 上的名字")
                } footer: {
                    Text("别名最多 32 个字符。保存后可在助手输入「在香港节点上继续」。别名不会修改电脑配置。你写进指令的文字会随任务发送。")
                }
            }
            .navigationTitle("设备别名").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存", action: save).disabled(issue != nil).accessibilityIdentifier("saveDeviceAlias")
                }
            }
            .onAppear {
                draft = device.alias ?? ""
                focused = true
            }
        }
    }

    private func save() {
        if fleet.rename(device, to: draft) { dismiss() }
    }
}

struct DevicePage: View {
    private let pairing: Device
    private var device: Device { fleet.devices.first { $0.samePairing(as: pairing) } ?? pairing }

    init(device: Device) { pairing = device }

    @EnvironmentObject private var fleet: Fleet
    @Environment(\.dismiss) private var dismiss
    @State private var group = ""
    @State private var tags = ""
    @State private var checkingIdentity = false
    @State private var editingAlias = false
    @State private var allProjects = false
    @State private var confirming = false
    @State private var busy = false
    @State private var failure: String?

    var body: some View {
        List {
            Section {
                HStack(spacing: 16) {
                    DeviceMark(device: device)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(device.name).font(.headline).accessibilityIdentifier("deviceTitle")
                        Text(device.label + " · " + (device.platform == "Darwin" ? "macOS" : device.platform))
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                LabeledContent("连接地址", value: device.address.endpoint.replacingOccurrences(of: "https://", with: ""))
                    .textSelection(.enabled)
                Button { editingAlias = true } label: {
                    HStack {
                        Label("设备别名", systemImage: "pencil")
                        Spacer()
                        Text(device.alias ?? "设置").foregroundStyle(.secondary).lineLimit(1)
                    }
                }.accessibilityIdentifier("editDeviceAlias")
                Button("核对原配对", systemImage: "checkmark.shield") { checkingIdentity = true }
                    .accessibilityIdentifier("inspectPairing")
                if fleet.online[device.id]?.peerSetup == true {
                    NavigationLink {
                        PeerSetupPage(source: device)
                    } label: {
                        Label("设备互联", systemImage: "point.3.connected.trianglepath.dotted")
                    }.accessibilityIdentifier("peerSetup")
                }
                DeviceReconnect(device: device)
            }
            if let status = fleet.online[device.id] {
                if !status.projects.isEmpty { projects(status) }
                Section("实时资源") {
                    if status.grants.contains("monitor") {
                        NavigationLink { MonitorPage(device: device) } label: {
                            Label("运行状态", systemImage: "waveform.path.ecg")
                        }
                    }
                    meter("CPU", status.cpu)
                    meter("内存", status.memory)
                    meter("磁盘", status.disk)
                    LabeledContent("剩余空间", value: ByteCountFormatter.string(fromByteCount: status.freeBytes, countStyle: .file))
                    LabeledContent("已运行", value: Duration.seconds(status.uptime).formatted(.units(allowed: [.days, .hours, .minutes], maximumUnitCount: 2)))
                }
            }
            Section(fleet.online[device.id] == nil ? "上次连接时的权限" : "设备权限") {
                ForEach(fleet.online[device.id]?.grants ?? device.grants, id: \.self) {
                    Label(Device.capabilities[$0] ?? $0, systemImage: "checkmark.shield")
                }
            }
            Section("归类") {
                TextField("分组", text: $group)
                TextField("标签，用逗号分隔", text: $tags)
            }
            Section {
                if let failure { Text(failure).foregroundStyle(.red) }
                Button("解除配对", role: .destructive) { confirming = true }.disabled(busy)
            } footer: {
                Text("解除配对会撤销这台手机的设备权限。设备离线时，也可以只移除手机上的密钥。")
            }
        }
        .task {
            group = device.group
            tags = device.tags.joined(separator: "，")
            await fleet.refresh(device)
        }
        .onDisappear { fleet.categorize(device, group: group, tags: tags) }
        .navigationTitle("设备详情").navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $checkingIdentity) { PairingIdentity(device: device) }
        .sheet(isPresented: $editingAlias) { DeviceAliasEditor(device: device) }
        .refreshable { await fleet.refresh(device) }
        .confirmationDialog("确认解除配对？", isPresented: $confirming, titleVisibility: .visible) {
            Button("撤销权限并移除", role: .destructive) { forget(local: false) }
            if fleet.errors[device.id] != nil {
                Button("仅从手机移除，保留远端授权", role: .destructive) { forget(local: true) }
            }
        }
    }

    private func projects(_ status: DeviceStatus) -> some View {
        let permitted = status.grants.contains("sessions")
        let items = ProjectSummary.list(status.projects, catalog: permitted ? fleet.catalogs[device.id] : nil)
        return Section("项目") {
            ForEach(items.prefix(allProjects ? items.count : 3)) { item in
                if permitted {
                    NavigationLink {
                        SessionList(scope: ProjectSessions(device: device, project: item.id)) { work in
                            if fleet.alertedDevice?.client == device.client { fleet.alertedDevice = nil }
                            fleet.open(work)
                        }
                        .navigationTitle(item.id).navigationBarTitleDisplayMode(.inline)
                    } label: {
                        HStack {
                            Label(item.id, systemImage: "folder")
                            Spacer()
                            if let count = item.count {
                                Text(item.busy == 0 ? "\(count) 个会话" : "\(item.busy) 个工作中 · 共 \(count) 个")
                                    .font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .accessibilityIdentifier("projectSessions-" + item.id)
                } else {
                    Label(item.id, systemImage: "folder")
                }
            }
            if items.count > 3 {
                Button(allProjects ? "收起项目" : "查看全部 \(items.count) 个项目") { allProjects.toggle() }
            }
        }
    }

    func meter(_ title: String, _ value: Double) -> some View {
        ProgressView(value: min(max(value, 0), 100), total: 100) {
            Text(title)
        } currentValueLabel: {
            Text("\(Int(value.rounded()))%").monospacedDigit()
        }.padding(.vertical, 3)
    }

    func forget(local: Bool) {
        busy = true
        Task {
            defer { busy = false }
            do {
                try await fleet.unpair(device, localOnly: local)
                dismiss()
            } catch { failure = error.localizedDescription }
        }
    }
}
