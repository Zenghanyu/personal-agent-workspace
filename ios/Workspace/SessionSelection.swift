import Foundation

/// Constrain a suggestion on the phone before sharing any candidate metadata.
/// No inventory of device names or pairing identities is added to the prompt.
struct SessionSelection {
    let prompt: String
    private var eligible: [LocatedSession] = []
    var choices: ArraySlice<LocatedSession> { eligible.prefix(400) }
    private(set) var issue: String?

    /// Keep ordinary chat out of the session picker, including its metadata.
    static func isContinuation(_ prompt: String) -> Bool {
        let command = #"^(?:请帮我|请|帮我)?\s*(?:在\s*[^，。,\n]{1,80}上\s*)?(?:继续|接着|接续|恢复上次|resume\b|continue\b)"#
        return prompt.range(of: command, options: [.regularExpression, .caseInsensitive]) != nil &&
            prompt.range(of: #"继续\s*(?:聊|解释|说|回答)"#, options: .regularExpression) == nil
    }

    init(_ input: String, devices: [Device], sessions: [LocatedSession],
         online: Set<String>, projects: [String: [String]], pinned: LocatedSession? = nil) {
        let names = Self.mentions(in: input, names: Set(devices.map(\.name)))
        let targets = devices.filter { names.contains($0.name) }
        // Adapt "在 Mac 上继续…" for nodes which expect an imperative first.
        // This is only the planning prompt. The task keeps the user's original text.
        let prefix = input.range(of: #"^(?:请帮我|请|帮我)?\s*在\s*[^，。,\n]{1,80}?\s*上\s*(?=继续|接着|接续|恢复上次)"#,
                                 options: .regularExpression)
        prompt = prefix.map { String(input[$0.upperBound...]) } ?? input
        if let prefix {
            let part = input[prefix].replacingOccurrences(of: #"^(?:请帮我|请|帮我)?\s*在\s*|\s*上\s*$"#,
                                                          with: "", options: .regularExpression)
            guard targets.contains(where: {
                $0.name.compare(part, options: [.caseInsensitive, .widthInsensitive]) == .orderedSame
            }) else {
                issue = "device_missing"
                return
            }
        }
        if targets.count > 1 {
            issue = "ambiguous_device"
            return
        }
        if let target = targets.first {
            guard online.contains(target.id) else { issue = "device_missing"; return }
            guard target.grants.contains("sessions"), target.grants.contains("resume") else {
                issue = "read_only"
                return
            }
        }
        let known = Set(sessions.map(\.session.project)).union(projects.values.joined())
        let selected = Self.mentions(in: prompt, names: known)
        guard selected.count <= 1 else { issue = "ambiguous_project"; return }
        let tools = Self.toolNames(in: prompt)
        guard !tools.ambiguous else { issue = "ambiguous_tool"; return }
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
        eligible = available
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
        let matches = choices.filter { $0.id == ref }
        guard matches.count == 1, let planned = matches.first else {
            throw WorkFailure(code: "session_changed")
        }
        let live = current.filter { $0.id == ref }
        guard live.count == 1, let value = live.first, online.contains(value.device.id),
              planned.device.client == value.device.client, planned.device.id == value.device.id,
              planned.device.address == value.device.address, planned.session == value.session else {
            throw WorkFailure(code: "session_changed")
        }
        guard value.device.grants.contains("resume"), value.device.grants.contains("sessions") else {
            throw WorkFailure(code: "read_only")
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
        guard eligible.allSatisfy({ $0.id == ref || value.session.updated - $0.session.updated >= 30 }) else {
            throw WorkFailure(code: "ambiguous_session")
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
