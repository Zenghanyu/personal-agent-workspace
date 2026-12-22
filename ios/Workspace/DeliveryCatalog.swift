import Foundation

/// A snapshot is private to one pairing. No server address, access token or local path is serialized.
struct DeliveryCatalog: Codable, Equatable, Sendable {
    let files: [Delivery]
    let checked: Date

    static func check(_ files: [Delivery]) throws {
        guard files.count <= 32_768, Set(files.map(\.id)).count == files.count else { throw NodeError.reply }
        try files.forEach { try $0.validate() }
    }

    func arrival(since previous: DeliveryCatalog?, on device: Device) -> WorkspaceNotice? {
        // Establish a baseline on a new installation instead of flooding the phone with old files.
        guard let previous else { return nil }
        let known = Set(previous.files.map(\.id))
        let added = files.filter { !known.contains($0.id) }
        guard let latest = added.first else { return nil }
        return WorkspaceNotice(route: latest.noticeRoute(for: device),
            title: added.count == 1 ? "有一份新成果" : "有 \(added.count) 份新成果", source: device.name)
    }

    func locate(_ route: RequestRoute, on device: Device) -> Delivery? {
        guard route.kind == .delivery, route.client == device.client,
              device.grants.contains("files") else { return nil }
        return files.first { $0.noticeRoute(for: device) == route }
    }
}

extension Fleet {
    func canReadFiles(_ device: Device) -> Bool {
        !blockedFiles.contains(device.client) &&
        devices.contains { $0.client == device.client && $0.id == device.id && $0.grants.contains("files") } &&
        (online[device.id]?.grants.contains("files") ?? true)
    }

    func invalidateFiles(_ device: Device) async {
        let client = device.client
        blockedFiles.insert(client)
        fileReads.removeValue(forKey: client)?.cancel()
        deliveries[client] = nil
        fileIssues[client] = nil
        arrivals[client] = nil
        nextFileCheck[client] = nil
        if openedDelivery?.client == client { openedDelivery = nil }
        await Downloads.shared.clear(device)
    }

    func restoreFiles(_ device: Device) async {
        let client = device.client
        guard canReadFiles(device), deliveries[client] == nil,
              (try? device.credential.read()) != nil,
              let cached = await Downloads.shared.catalog(device),
              !Task.isCancelled, canReadFiles(device), deliveries[client] == nil else { return }
        deliveries[client] = cached
    }

    @discardableResult
    func synchronizeFiles(_ device: Device, force: Bool = false) async -> Bool {
        let client = device.client
        guard canReadFiles(device) else { return false }
        if let load = fileReads[client] { return await load.value }
        guard force || (nextFileCheck[client] ?? .distantPast) <= Date() else {
            return deliveries[client] != nil && fileIssues[client] == nil
        }
        nextFileCheck[client] = Date().addingTimeInterval(30)
        let task = Task { @MainActor in
            await restoreFiles(device)
            guard !Task.isCancelled, canReadFiles(device) else { return false }
            do {
                let files = try await Node(device).deliveries()
                guard !Task.isCancelled, canReadFiles(device) else { return false }
                if files.contains(where: { $0.job != nil }) {
                    guard let current = devices.first(where: { $0.client == client }),
                          current.hasTaskFileGrants else { throw NodeError.reply }
                }
                let index = DeliveryCatalog(files: files, checked: Date())
                let previous = deliveries[client]
                let notice = index.arrival(since: previous, on: device)
                let write = files != previous?.files || fileIssues[client] != nil ||
                    previous.map { abs($0.checked.timeIntervalSinceNow) >= 300 } == true
                var issue: String?
                if write {
                    do { try await Downloads.shared.remember(index, on: device) }
                    catch { issue = "成果已同步，本机暂时无法保存离线列表。" }
                }
                guard !Task.isCancelled, canReadFiles(device) else { return false }
                if (write && issue == nil) || files != previous?.files { deliveries[client] = index }
                if fileIssues[client] != issue { fileIssues[client] = issue }
                if let notice, fileNotificationsEnabled {
                    arrivals[client] = notice
                } else if arrivals[client] != nil {
                    arrivals[client] = nil
                }
                return true
            } catch {
                guard !Task.isCancelled, canReadFiles(device) else { return false }
                switch error {
                case NodeError.unauthorized, NodeError.forbidden:
                    await invalidateFiles(device)
                default:
                    let issue = TransferError.explain(error)
                    if fileIssues[client] != issue { fileIssues[client] = issue }
                }
                return false
            }
        }
        fileReads[client] = task
        let result = await task.value
        if !task.isCancelled { fileReads[client] = nil }
        return result
    }
}
