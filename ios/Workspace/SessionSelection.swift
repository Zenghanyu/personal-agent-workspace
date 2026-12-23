import Foundation

/// Constrain a suggestion on the phone before sharing any candidate metadata.
/// No inventory of device names or pairing identities is added to the prompt.
struct SessionSelection {
    let prompt: String
    private var eligible: [LocatedSession] = []
    var choices: ArraySlice<LocatedSession> { eligible.prefix(400) }
    private(set) var issue: String?

    private struct Command {
        let device: String?
        let tool: String?
        let action: String
        let body: String
        let quotedProjects: [String]
        let remaining: String

        var deviceText: String { [device, remaining].compactMap { $0 }.joined(separator: "\n") }
        var toolText: String { [tool, remaining].compactMap { $0 }.joined(separator: "\n") }
        // The local filter has already resolved explicit tools and quoted
        // projects. A second free-text match could read a name as another tool.
        var preview: String { quotedProjects.isEmpty && tool == nil ? action + body : action }
    }

    private static let projectPattern: NSRegularExpression = {
        let quoted = #"(?:「([^」\n]*)」|『([^』\n]*)』|“([^”\n]*)”|"([^"\n]*)")"#
        return try! NSRegularExpression(
            pattern: quoted + #"\s*项目|(?:项目|\bproject\b)\s*[:：]?\s*"# + quoted,
            options: .caseInsensitive
        )
    }()

    private static func projectFields(_ body: String) -> (names: [String], remaining: String) {
        var names = [String]()
        let bounds = NSRange(body.startIndex..., in: body)
        let matches = projectPattern.matches(in: body, range: bounds)
        guard !matches.isEmpty else { return ([], body) }
        let remaining = NSMutableString(string: body)
        for match in matches.reversed() {
            for index in 1..<match.numberOfRanges {
                if let range = Range(match.range(at: index), in: body) {
                    names.append(String(body[range]).trimmingCharacters(in: .whitespaces))
                    break
                }
            }
            remaining.replaceCharacters(in: match.range, with: "\n")
        }
        return (names, remaining as String)
    }

    private static func command(_ text: String) -> Command? {
        // Prefer the explicit 在…上 boundary. "常用服务器" can otherwise
        // turn into the computer "常" and an unrelated tool selector.
        let pattern = #"^(?:请帮我|请|帮我)?\s*(?:在\s*(?:「([^」\n]{1,96})」\s*上?|([^，。,\n]{1,96}?)\s*上|([^，。,\n]{1,80}?))\s*)?(?:用\s*([^，。,\n]{1,40}?)\s*)?(继续|接着|接续|恢复上次|resume\b|continue\b)([\s\S]*)$"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        func capture(_ i: Int) -> String? {
            Range(match.range(at: i), in: text).map { String(text[$0]) }
        }
        let action = capture(5) ?? ""
        var body = capture(6) ?? ""
        var device = capture(1) ?? capture(2) ?? capture(3)
        // A named device must stay an explicit selector even after the alias
        // is cleared. Never interpret a missing alias as "most recent device".
        if device == nil, ["resume", "continue"].contains(action.lowercased()),
           let start = body.range(of: #"^\s+on\s+["“]"#, options: [.regularExpression, .caseInsensitive]) {
            let rest = body[start.upperBound...]
            let quote: Character = body[start].last == "“" ? "”" : "\""
            if let end = rest.firstIndex(of: quote) {
                device = String(rest[..<end]).trimmingCharacters(in: .whitespaces)
                body = String(rest[rest.index(after: end)...])
            } else {
                device = ""
            }
        }
        let fields = projectFields(body)
        return Command(device: device, tool: capture(4), action: action, body: body,
                       quotedProjects: fields.names, remaining: fields.remaining)
    }

    /// Keep ordinary chat out of the session picker, including its metadata.
    static func isContinuation(_ prompt: String) -> Bool {
        guard let command = command(prompt) else { return false }
        return command.action != "继续" ||
            command.body.range(of: #"^\s*(?:聊|解释|说|回答)"#, options: .regularExpression) == nil
    }

    private static func names(of device: Device) -> Set<String> {
        var names = Set(device.searchNames)
        if let alias = device.alias { names.insert(alias) }
        if device.role == "primary" { names.formUnion(["主设备", "主电脑"]) }
        else { names.insert("副设备") }
        if device.role == "host" { names.insert("智能体主机") }
        return names
    }

    static func destinations(in input: String, devices: [Device], defaultHost: String? = nil) -> [Device] {
        let names = mentions(in: command(input)?.deviceText ?? input, names: Set(devices.flatMap(Self.names)))
        return devices.filter { device in
            var aliases = Self.names(of: device)
            if let defaultHost, defaultHost != device.client, device.pairingName != "智能体主机" {
                aliases.remove("智能体主机")
            }
            return !aliases.isDisjoint(with: names)
        }
    }

    static func requestsHost(_ input: String) -> Bool {
        (command(input)?.deviceText ?? input).contains("智能体主机")
    }

    static func destinationIssue(in input: String, devices: [Device], targets: [Device]) -> String? {
        let parsed = command(input)
        if let part = parsed?.device {
            let key = Device.nameKey(part)
            guard !key.isEmpty, targets.contains(where: {
                names(of: $0).contains { Device.nameKey($0) == key }
            }) else { return "device_missing" }
            // Without a separator, part of a longer name can look like the
            // beginning of a tool or action. Require a quoted name in that case.
            if let prefix = input.range(of: #"^(?:请帮我|请|帮我)?\s*在\s*(?!「)"#, options: .regularExpression) {
                let phrase = Device.nameKey(String(input[prefix.upperBound...]))
                if devices.contains(where: { device in
                    names(of: device).contains { name in
                        let candidate = Device.nameKey(name)
                        return candidate != key && candidate.hasPrefix(key) && phrase.hasPrefix(candidate)
                    }
                }) { return "ambiguous_device" }
            }
        }
        if targets.count > 1 { return "ambiguous_device" }
        if parsed?.device == nil, let alias = targets.first?.alias,
           !mentions(in: parsed?.remaining ?? input, names: [alias]).isEmpty {
            return "explicit_device_alias"
        }
        return nil
    }

    // Only interpret explicit project selectors. A bare "继续这个项目" asks for recency.
    private static func namesMissingProject(_ body: String, selected: Set<String>, devices: [Device]) -> Bool {
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        // Complete fields have been consumed. A dangling quote must not
        // select the newest unrelated session.
        if text.range(of: #"(?:项目|\bproject\b)\s*[:：]?\s*[「『“"]|[」』”"]\s*项目"#,
                      options: [.regularExpression, .caseInsensitive]) != nil { return true }
        func matches(_ name: String) -> Bool {
            selected.contains { $0.compare(name, options: [.caseInsensitive, .widthInsensitive]) == .orderedSame }
        }
        for pattern in [#"项目\s*[：:]\s*([^\s，。,:：]+)"#, #"\bproject\s+([\w.-]+)"#] {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
                  let hit = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let range = Range(hit.range(at: 1), in: text) else { continue }
            let name = String(text[range])
            return !matches(name) && !selected.contains(where: {
                $0.lowercased().hasPrefix(name.lowercased() + " ") && text[range.lowerBound...].lowercased().hasPrefix($0.lowercased())
            })
        }
        guard let range = text.range(of: #"^[^\s，。,\n]{1,255}?(?=\s*项目)"#, options: .regularExpression)
        else { return false }
        let name = String(text[range])
        if matches(name) || matches(name + "项目") { return false }
        if ["当前", "这个", "那个", "上次的", "刚才的", "原来的", "之前的", "最近的", "本", "该"].contains(name) {
            return false
        }
        if devices.flatMap(Self.names).contains(where: { alias in
            ["", "的", "上的"].contains { (alias + $0).caseInsensitiveCompare(name) == .orderedSame }
        }) { return false }
        return Self.toolNames(in: name).names.isEmpty
    }

    init(_ input: String, devices: [Device], sessions: [LocatedSession],
         online: Set<String>, projects: [String: [String]], pinned: LocatedSession? = nil,
         unscanned: Set<String> = [], defaultHost: String? = nil) {
        let command = Self.command(input)
        let targets = Self.destinations(in: input, devices: devices, defaultHost: defaultHost)
        // Only normalize the planning prompt. The executor receives the original text.
        prompt = command?.preview ?? input
        if let reason = Self.destinationIssue(in: input, devices: devices, targets: targets) {
            issue = reason
            return
        }
        if let target = targets.first {
            guard online.contains(target.id) else { issue = "device_missing"; return }
            guard target.grants.contains("sessions"), target.grants.contains("resume") else {
                issue = "read_only"
                return
            }
        }
        if pinned == nil && (targets.isEmpty ? devices : targets).contains(where: {
            unscanned.contains($0.id) && $0.grants.contains("sessions")
        }) {
            issue = "session_scan_pending"
            return
        }
        let tools = Self.toolNames(in: command?.toolText ?? input)
        guard !tools.ambiguous else { issue = "ambiguous_tool"; return }
        let known = Set(sessions.map(\.session.project)).union(projects.values.joined())
        var selected = Self.mentions(in: command?.remaining ?? input, names: known)
        for name in command?.quotedProjects ?? [] {
            let matches = known.filter {
                $0.compare(name, options: [.caseInsensitive, .widthInsensitive]) == .orderedSame
            }
            guard !name.isEmpty, !matches.isEmpty else { issue = "project_missing"; return }
            selected.formUnion(matches)
        }
        guard selected.count <= 1 else { issue = "ambiguous_project"; return }
        if let command, Self.namesMissingProject(command.remaining, selected: selected, devices: targets) {
            issue = "project_missing"
            return
        }
        if let requested = command?.tool, Self.toolNames(in: requested).names.isEmpty {
            issue = "tool_unavailable"
            return
        }
        if let pinned, (targets.first.map { $0.client != pinned.device.client } == true ||
                           (!tools.names.isEmpty && !tools.names.contains(pinned.session.tool)) ||
                           (!selected.isEmpty && !selected.contains(pinned.session.project))) {
            issue = "session_conflict"
            return
        }
        let scoped = sessions.filter { item in
            (pinned == nil || (pinned?.device.client == item.device.client && pinned?.id == item.id)) &&
            (targets.isEmpty || targets[0].client == item.device.client) &&
            (selected.isEmpty || selected.contains(item.session.project))
        }
        if let project = selected.first, targets.isEmpty, pinned == nil {
            var owners = Set(scoped.map(\.device.id))
            for (id, names) in projects where names.contains(project) { owners.insert(id) }
            guard owners.count <= 1 else { issue = "ambiguous_device"; return }
        }
        let matching = scoped.filter { tools.names.isEmpty || tools.names.contains($0.session.tool) }
        let available = matching.filter { online.contains($0.device.id) && $0.device.grants.contains("sessions") }
        if available.isEmpty && !matching.isEmpty { issue = "device_missing"; return }
        // Respect the same 30-second ambiguity window as the Ruby planner, including
        // offline matches which must never be sent to the planner as viable choices.
        if let best = available.map(\.session.updated).max(),
           matching.contains(where: { !online.contains($0.device.id) && best - $0.session.updated < 30 }) {
            issue = "recent_session_offline"
            return
        }
        let sorted = available.sorted { $0.session.updated > $1.session.updated }
        // A preview carries no device IDs. Don't send an ambiguous latest
        // reference, even when the other computer falls beyond the first 400.
        if let first = sorted.first, sorted.dropFirst().contains(where: {
            $0.id == first.id && $0.device.id != first.device.id
        }) {
            issue = "ambiguous_device"
            return
        }
        eligible = sorted
    }

    // Also check tool names on the phone. A previously selected conversation bypasses the Ruby preview.
    static func toolNames(in text: String) -> (names: Set<String>, ambiguous: Bool) {
        func has(_ pattern: String) -> Bool {
            text.range(of: "(?<![a-z0-9_-])(?:" + pattern + ")(?![a-z0-9_-])",
                       options: [.regularExpression, .caseInsensitive]) != nil
        }
        var tools = Set<String>()
        if has(#"codex\s*(?:app|desktop|桌面版)"#) { tools.insert("Codex App") }
        if has(#"codex\s*(?:cli|命令行)"#) { tools.insert("Codex CLI") }
        let generic = tools.isEmpty && has("codex")
        if generic { tools.formUnion(["Codex App", "Codex CLI"]) }
        if has(#"claude(?:\s*code)?"#) { tools.insert("Claude Code") }
        if has(#"omp|oh[\s-]*my[\s-]*pi"#) { tools.insert("OMP") }
        if has(#"deepseek\s*harness|dsh"#) { tools.insert("DeepSeek Harness") }
        return (tools, tools.count > (generic ? 2 : 1))
    }

    private func verified(_ ref: String, current: [LocatedSession], online: Set<String>) throws -> LocatedSession {
        // The planner returns a reference without any device identity. It must
        // identify one candidate in the entire scope, including beyond the wire limit.
        guard let planned = choices.first(where: { $0.id == ref }),
              eligible.filter({ $0.id == ref }).count == 1 else {
            throw WorkFailure(code: "session_changed")
        }
        let live = current.filter { $0.device.id == planned.device.id && $0.id == ref }
        guard live.count == 1, let value = live.first, online.contains(value.device.id),
              planned.device.client == value.device.client, planned.device.id == value.device.id,
              planned.device.address == value.device.address, planned.session == value.session else {
            throw WorkFailure(code: "session_changed")
        }
        guard value.device.grants.contains("resume"), value.device.grants.contains("sessions") else {
            throw WorkFailure(code: "read_only")
        }
        guard eligible.allSatisfy({ $0.id == ref || value.session.updated - $0.session.updated >= 30 }) else {
            throw WorkFailure(code: "ambiguous_session")
        }
        return value
    }

    func target(for ref: String, current: [LocatedSession], online: Set<String>) throws -> LocatedSession {
        let value = try verified(ref, current: current, online: online)
        guard value.session.state == "idle", value.session.resumable else { throw WorkFailure(code: "read_only") }
        return value
    }

    func busyTarget(for ref: String, current: [LocatedSession], online: Set<String>) throws -> LocatedSession {
        let value = try verified(ref, current: current, online: online)
        guard value.session.state == "busy", value.session.canWaitForIdle == true else {
            throw WorkFailure(code: "session_busy")
        }
        return value
    }

    /// Longest match at each occurrence. "Mac Mini" only names one device,
    /// while "Mac 和 Mac Mini" explicitly names two. Allow adjacent Chinese.
    static func mentions(in text: String, names: Set<String>) -> Set<String> {
        var hits: [(name: String, range: Range<String.Index>)] = []
        func token(_ c: Character) -> Bool {
            c.isASCII && (c.isLetter || c.isNumber || c == "_" || c == "-")
        }
        for name in names where !name.isEmpty {
            var from = text.startIndex
            while from < text.endIndex,
                  let span = text.range(of: name, options: [.caseInsensitive, .widthInsensitive],
                                        range: from..<text.endIndex) {
                guard !span.isEmpty else { break }
                from = span.upperBound
                if span.lowerBound != text.startIndex, token(text[span.lowerBound]),
                   token(text[text.index(before: span.lowerBound)]) { continue }
                if span.upperBound != text.endIndex, token(text[text.index(before: span.upperBound)]),
                   token(text[span.upperBound]) { continue }
                hits.append((name, span))
            }
        }
        hits.sort {
            if $0.range.lowerBound != $1.range.lowerBound { return $0.range.lowerBound < $1.range.lowerBound }
            return $0.range.upperBound > $1.range.upperBound
        }
        var result = Set<String>()
        var outer: Range<String.Index>?
        for hit in hits {
            if let outer, outer != hit.range, outer.upperBound >= hit.range.upperBound { continue }
            result.insert(hit.name)
            outer = hit.range
        }
        return result
    }
}
