import Foundation

enum FinderKind: String, CaseIterable, Sendable {
    case request = "待处理", file = "文件", job = "任务", session = "会话", project = "项目", device = "设备"

    var symbol: String {
        switch self {
        case .request: "bell.badge"
        case .file: "doc"
        case .job: "checklist"
        case .session: "bubble.left.and.bubble.right"
        case .project: "folder"
        case .device: "desktopcomputer"
        }
    }
}

struct FinderRow: Identifiable, Sendable, Equatable {
    struct Key: Hashable, Sendable {
        let kind: FinderKind
        let client, item: String
    }
    let id: Key
    let title, detail, keywords, symbol: String
    let flags: Set<String>
    let time: TimeInterval?
    var kind: FinderKind { id.kind }
}

struct FinderResults: Sendable {
    var rows: [FinderRow] = []
    var total = 0
}

struct FinderSource: Sendable {
    let device: Device
    let online: Bool
    let projects: [String]
    let requests: [RequestSummary]
    let sessions: [AgentSession]
    let jobs: [WorkItem]
    let deliveries: [Delivery]
    var requestTimes: [RequestRoute: Double] = [:]

    func visit(_ include: (FinderRow) -> Void) {
        let position = device.role == "primary" ? "主设备 主电脑 primary" :
                       (device.role == "host" ? "副设备 智能体主机 服务器 vps host" : "副设备 secondary")
        let os = device.platform == "Darwin" ? "mac macos 苹果电脑" :
                 (device.platform == "Windows" ? "windows win" : device.platform + " vps 服务器")
        let facts = (device.searchNames + [device.group, position, os, device.platform] + device.tags).joined(separator: " ")
        func emit(_ kind: FinderKind, _ id: String, _ title: String, _ detail: String,
                  _ flags: Set<String> = [], time: Double? = nil, terms: String = "", symbol: String? = nil) {
            guard !Task.isCancelled else { return }
            include(FinderRow(id: .init(kind: kind, client: device.client, item: id),
                              title: title, detail: detail, keywords: facts + " " + terms,
                              symbol: symbol ?? kind.symbol, flags: flags.union([online ? "online" : "offline"]),
                              time: time))
        }
        emit(.device, device.id, device.name, device.label + (online ? " · 在线" : " · 离线"), symbol: device.icon)
        var activity: [String: Double] = [:]
        for item in sessions { activity[item.project] = max(activity[item.project] ?? 0, item.updated) }
        for item in jobs {
            if let project = item.project { activity[project] = max(activity[project] ?? 0, item.updated) }
        }
        for file in deliveries {
            if let project = file.project { activity[project] = max(activity[project] ?? 0, file.published ?? file.modified) }
        }
        for project in Set(projects).union(activity.keys).sorted() {
            emit(.project, project, project, device.name, time: activity[project])
        }
        for request in requests {
            let flag = request.question ? "question" : "permission"
            emit(.request, request.id.key, request.caption, request.context, [flag],
                 time: requestTimes[request.id], symbol: request.symbol)
        }
        let tools = Dictionary(sessions.map { ($0.ref, $0.tool) }, uniquingKeysWith: { first, _ in first })
        for session in sessions {
            var flags: Set<String> = [session.state]
            let resumable = session.resumable && device.grants.contains("resume") && session.state == "idle"
            if resumable && online { flags.insert("resumable") }
            emit(.session, session.ref, session.project, device.name + " · " + session.tool +
                 " · " + (online ? (session.resumable && !resumable ? "只读" : session.label) : "离线"),
                 flags, time: session.updated)
        }
        for job in jobs {
            let tool = job.ref.flatMap { tools[$0] }
            let detail = [device.name, job.project, tool, job.title].compactMap { $0 }.joined(separator:" · ")
            var states: Set<String> = [job.state]
            if job.active { states.insert("active") }
            if job.publishedFiles { states.insert("output") }
            if ["failed","interrupted"].contains(job.state) { states.insert("problem") }
            emit(.job, job.id, String(job.prompt.prefix(128)), detail, states, time: job.updated,
                 terms: String((job.result ?? "").prefix(128)), symbol: job.icon)
        }
        for file in deliveries {
            guard !Task.isCancelled else { return }
            var states = Set<String>()
            var context = [device.name, file.origin].compactMap { $0 }
            if let cache = file.cache {
                states.insert("cached")
                context.append(cache.until)
            }
            let ext = (file.name as NSString).pathExtension.lowercased()
            if ["png","heic","jpg","jpeg","gif","webp","heif","tiff","bmp"].contains(ext) { states.insert("image") }
            if ["xlsx","xls","numbers","csv","tsv"].contains(ext) { states.insert("sheet") }
            if ["pptx","ppt","key"].contains(ext) { states.insert("slides") }
            if ["mp4","mov","m4v","webm"].contains(ext) { states.insert("video") }
            emit(.file, file.id, file.name, context.joined(separator:" · "), states,
                 time: file.published ?? file.modified, terms: ext,
                 symbol: file.cache == nil ? "doc" : "clock")
        }
    }
}

/// Deterministic, local filters. We never send free text to a node or a model.
struct FinderQuery: Sendable {
    private(set) var kind: FinderKind?
    private(set) var flags = Set<String>()
    private var interval: DateInterval?
    private var words: [String] = []
    private var literal: String?

    private static func fold(_ value: String) -> String {
        value.folding(options: [.caseInsensitive,.widthInsensitive,.diacriticInsensitive],
                      locale: Locale(identifier: "en_US_POSIX"))
    }

    init(_ input: String, scope: FinderKind? = nil, now: Date = Date(), calendar: Calendar = .current) {
        var query = Self.fold(String(input.prefix(240))).trimmingCharacters(in: .whitespacesAndNewlines)
        if query.count > 2 && ((query.hasPrefix("\"") && query.hasSuffix("\"")) ||
                               (query.hasPrefix("“") && query.hasSuffix("”"))) {
            literal = String(query.dropFirst().dropLast())
            kind = scope
            return
        }
        // Mark word boundaries for common English commands without stripping fragments of device names.
        query = " " + query + " "
        func take(_ names: [String]) -> Bool {
            var found = false
            for word in names where query.contains(word) {
                query = query.replacingOccurrences(of: word, with: " ")
                found = true
            }
            return found
        }
        let start = calendar.startOfDay(for: now)
        if take(["昨天","昨日"," yesterday "]), let prior = calendar.date(byAdding:.day,value:-1,to:start) {
            interval = DateInterval(start:prior,end:start)
        } else if take(["今天","今日"," today "]) {
            interval = calendar.dateInterval(of:.day,for:now)
        } else if take(["本周","这周"," this week "]) {
            interval = calendar.dateInterval(of:.weekOfYear,for:now)
        } else if take(["最近七天","最近7天","近七天","近7天","最近一周"," last week "]),
                  let prior = calendar.date(byAdding:.day,value:-6,to:start) {
            interval = DateInterval(start:prior,end:now.addingTimeInterval(1))
        }
        let rules: [(String,FinderKind?,[String])] = [
            ("permission",.request,["待批准","要我批准","待审批","审批","待授权","授权"," permission "," approvals "]),
            ("question",.request,["等我回答","待回答","提问","问我的问题"," questions "]),
            ("resumable",.session,["可接续","可以接续","可继续"," resumable "]),
            ("busy",.session,["正在工作","忙碌"," busy "]),
            ("active",.job,["还没做完","尚未完成","未完成","进行中","没做完"," active "]),
            ("failed",.job,["失败"," failed "]), ("problem",.job,["异常","出错"," errors "]),
            ("interrupted",.job,["中断"," interrupted "]), ("cancelled",.job,["已取消"," cancelled "]),
            ("completed",.job,["已完成","完成了"," completed "]),
            ("output",.job,["有成品","有成果"]),
            ("cached",.file,["暂存"," cached "]), ("image",.file,["图片","照片"," images "," photos "]),
            ("sheet",.file,["表格"," spreadsheets "]), ("slides",.file,["演示文稿","幻灯片"," slides "]),
            ("video",.file,["视频"," videos "]),
            ("offline",nil,["不在线","离线"," offline "]), ("online",nil,["在线"," online "])
        ]
        for (flag, category, phrases) in rules where take(phrases) {
            flags.insert(flag)
            if kind == nil { kind = category }
        }
        let categories: [(FinderKind,[String])] = [
            (.request,["待处理","待确认"," requests "]), (.file,["文件","成品","成果"," files "," file "]),
            (.job,["任务"," jobs "," tasks "]),(.session,["会话"," sessions "," session "]),
            (.project,["项目"," projects "," project "]),(.device,["设备","机器"," devices "," device "])
        ]
        for (category, phrases) in categories where take(phrases) {
            if kind == nil { kind = category }
        }
        if kind == nil && !flags.isDisjoint(with: ["online","offline"]) { kind = .device }
        kind = scope ?? kind
        _ = take(["帮我找一下","帮我找","给我看","查找","搜索","找一下","看看","查看","都有哪些","有哪些",
                  "哪些","什么","最近","最新","等我","需要我","请","上面","里面","上的","里的","的"," find "," show "," my "," on "])
        words = query.components(separatedBy: CharacterSet.whitespacesAndNewlines.union(.init(charactersIn: "，。？?、!！")))
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn:"上下里在")) }
            .filter { !$0.isEmpty && !["我","了","有","找","中","一","都","帮我"].contains($0) }
    }

    private func score(_ row: FinderRow) -> Int? {
        guard kind == nil || kind == row.kind, flags.isSubset(of: row.flags) else { return nil }
        if let interval {
            guard let time = row.time, time >= interval.start.timeIntervalSince1970,
                  time < interval.end.timeIntervalSince1970 else { return nil }
        }
        guard literal != nil || !words.isEmpty else { return 0 }
        let title = Self.fold(row.title)
        let text = title + " " + Self.fold(row.detail + " " + row.keywords)
        var score = 0
        for term in literal.map({ [$0] }) ?? words {
            guard text.contains(term) else { return nil }
            if title == term { score += 6 }
            else if title.hasPrefix(term) { score += 3 }
            else if title.contains(term) { score += 2 }
            else { score += 1 }
        }
        return score
    }

    func run(_ sources: [FinderSource], limit: Int = 120, withinProject: Bool = false) -> FinderResults {
        guard limit > 0 else { return FinderResults() }
        var candidates: [(Int,FinderRow)] = []
        func better(_ left: (Int,FinderRow), _ right: (Int,FinderRow)) -> Bool {
            if left.0 != right.0 { return left.0 > right.0 }
            if left.1.kind != right.1.kind && (left.1.kind == .request || right.1.kind == .request) {
                return left.1.kind == .request
            }
            if left.1.time != right.1.time { return (left.1.time ?? 0) > (right.1.time ?? 0) }
            let order = left.1.title.localizedStandardCompare(right.1.title)
            if order != .orderedSame { return order == .orderedAscending }
            return (left.1.id.client, left.1.kind.rawValue, left.1.id.item) <
                   (right.1.id.client, right.1.kind.rawValue, right.1.id.item)
        }
        var total = 0
        for source in sources {
            if Task.isCancelled { return FinderResults() }
            source.visit { row in
                if withinProject && (row.kind == .project || row.kind == .device) { return }
                guard let rank = score(row) else { return }
                total += 1
                candidates.append((rank,row))
                if candidates.count >= limit * 2 {
                    candidates.sort(by: better)
                    candidates.removeLast(candidates.count - limit)
                }
            }
        }
        let best = candidates.sorted(by: better)
        return FinderResults(rows: best.prefix(max(0,limit)).map(\.1),total:total)
    }
}
