import Foundation

/// Unfiltered task summaries fetched only on demand, kept for the life of the sheet.
struct SearchHistory: Sendable {
    private(set) var jobs: [String: [WorkItem]] = [:]
    private var exhausted = Set<String>()

    mutating func prune(_ devices: [Device], current: [String: [WorkItem]]) {
        let valid = Dictionary(uniqueKeysWithValues: devices.filter { current[$0.id] != nil }.map { ($0.client, $0) })
        jobs = jobs.compactMapValues { $0.isEmpty ? nil : $0 }.filter { valid[$0.key] != nil }
        for (client, device) in valid where jobs[client] != nil {
            jobs[client] = jobs[client]?.filter { device.grants.contains($0.action) }
        }
        exhausted.formIntersection(valid.keys)
    }

    func cursor(_ device: Device, current: [WorkItem]) -> Double? {
        guard !exhausted.contains(device.client), current.count >= 40 || jobs[device.client] != nil else { return nil }
        return (current + (jobs[device.client] ?? [])).map(\.created).min()
    }

    mutating func append(_ page: [WorkItem], for device: Device, before: Double) {
        guard page.count <= 100, page.allSatisfy({ $0.created < before }) else {
            exhausted.insert(device.client)
            return
        }
        var known = Set((jobs[device.client] ?? []).map(\.id))
        jobs[device.client, default: []] += page.filter { device.grants.contains($0.action) && known.insert($0.id).inserted }
        if page.count < 100 { exhausted.insert(device.client) }
    }
}

struct SearchProject: Identifiable, Hashable {
    let client, name: String
    var id: String { client + "/" + name }
}

extension Fleet {
    func searchSources(in project: SearchProject?, history older: SearchHistory) -> [FinderSource] {
        let pending = Dictionary(grouping: requests, by: { $0.id.client })
        return devices.compactMap { device -> FinderSource? in
            if let project, project.client != device.client { return nil }
            let status = online[device.id]
            let grants = Set(device.grants).intersection(status?.grants ?? device.grants)
            let allowed = status.map { Set($0.projects) }
            func belongs(_ name: String?) -> Bool {
                guard let name else { return true }
                return allowed?.contains(name) ?? true
            }
            let sessions = grants.contains("sessions") ? (catalogs[device.id]?.sessions ?? []).filter {
                belongs($0.project)
            } : []
            var known = Set<String>()
            let current = history[device.id]
            let jobs = ((current ?? []) + (current == nil ? [] : (older.jobs[device.client] ?? []))).filter {
                grants.contains($0.action) && belongs($0.project) && known.insert($0.id).inserted
            }
            let items = (pending[device.client] ?? []).filter { item in
                guard status != nil else { return false }
                if item.id.kind == .job { return jobs.contains { $0.id == item.id.id && $0.state == "waiting" } }
                return grants.contains(item.desktop ? "review" : "resume") && belongs(item.project)
            }
            var dates = [RequestRoute: Double]()
            for item in items {
                dates[item.id] = item.id.kind == .job ? jobs.first { $0.id == item.id.id }?.created :
                    reviewItems[device.id]?.first { $0.id == item.id.id }?.created
            }
            var files: [Delivery] = []
            if canReadFiles(device) {
                files = deliveries[device.client]?.files ?? []
                if !device.hasTaskFileGrants || status?.hasTaskFileGrants == false {
                    files = files.filter { $0.job == nil }
                }
            }
            let source = FinderSource(device: device, online: status != nil, projects: status?.projects ?? [],
                                      requests: items, sessions: sessions, jobs: jobs,
                                      deliveries: files, requestTimes: dates)
            return source
        }
    }
}

extension FinderSource {
    /// Run the potentially large project/file filters on the search worker.
    func matching(_ project: SearchProject?, now: TimeInterval) -> FinderSource {
        let allowed = Set(projects)
        let files = deliveries.filter { file in
            if let cache = file.cache, cache.expires <= now { return false }
            if online, let name = file.project, !allowed.contains(name) { return false }
            return project == nil || file.project == project?.name
        }
        return Self(device: device, online: online, projects: project == nil ? projects : [],
                    requests: requests.filter { project == nil || $0.project == project?.name },
                    sessions: sessions.filter { project == nil || $0.project == project?.name },
                    jobs: jobs.filter { project == nil || $0.project == project?.name },
                    deliveries: files, requestTimes: requestTimes)
    }
}
