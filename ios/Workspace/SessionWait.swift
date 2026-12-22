import Foundation

/// A suggestion is transient. A real reservation is created only from the review sheet.
struct SessionWait {
    let host: Device
    let target: PlanTarget
    let origin: Conversation
    let text: String
    let mustAsk: Bool
    let collect: Bool

    init?(host: Device, targets: [PlanTarget], session: LocatedSession, origin: Conversation,
          text: String, policy: ApprovalPlan, collect: Bool) {
        let matches = targets.filter {
            $0.device.client == session.device.client && $0.device.id == session.device.id &&
            $0.device.address == session.device.address && $0.session == session.session
        }
        guard matches.count == 1, let match = matches.first, match.canWait,
              session.session.state == "busy", host.grants.contains("chat"),
              origin.ref == nil || (origin.ref == session.id && origin.deviceID == session.device.id)
        else { return nil }
        self.host = host
        self.target = match
        self.origin = origin
        self.text = text
        self.mustAsk = policy.asks
        self.collect = collect && match.offersFiles
    }

    // Heartbeats and state may change while waiting. The identity, tool, endpoint
    // and project may not, even if another session with the same name is newer.
    func current(host: Device?, targets: [PlanTarget], conversation: Conversation, text: String) -> PlanTarget? {
        guard let host, host.client == self.host.client, host.id == self.host.id,
              host.address == self.host.address, host.grants.contains("chat"),
              conversation == origin, self.text == text else { return nil }
        let matches = targets.filter { $0.id == target.id }
        guard matches.count == 1, let live = matches.first,
              live.device.address == target.device.address, live.tool == target.tool,
              live.project == target.project, live.canWait else { return nil }
        return live
    }

    func launch(_ live: PlanTarget, policy: ApprovalPlan, collecting: Bool) throws -> PlanLaunch {
        guard current(host: host, targets: [live], conversation: origin, text: text) != nil
        else { throw WorkFailure(code: "session_changed") }
        let name = "接续 \(live.tool) · " + String((live.session?.ref ?? "").prefix(6))
        let step = PlanDraftStep(prompt: text, target: live.id, waitForIdle: true)
        return try PlanLaunch(host: host, title: name, hours: 6, steps: [step], targets: [live],
                              collectFiles: collect && collecting, omitMemory: false) { _, _ in
            if mustAsk && !policy.asks {
                return ApprovalPlan(mode: .assisted, requestConfirmation: true, action: "resume", allowed: false)
            }
            return policy
        }
    }

    func permits(_ plan: PlanLaunch, on live: PlanTarget, policy: ApprovalPlan, collecting: Bool) -> Bool {
        guard plan.host.client == host.client, plan.host.address == host.address,
              plan.items.count == 1, let item = plan.items.first, item.waitForIdle,
              item.target.id == target.id, item.task.ref == live.session?.ref,
              item.task.project == live.project, item.target.tool == live.tool, item.task.prompt == text,
              current(host: host, targets: [live], conversation: origin, text: text) != nil,
              !item.task.collect || (collect && collecting && live.offersFiles) else { return false }
        return !item.task.wouldStart || (!mustAsk && !policy.asks)
    }
}
