import AppKit
import ApplicationServices
import Security

/// This adapter only uses public Mac application and Accessibility APIs.
/// It never opens an internal executable or sends global keys or pasteboard data.
final class MacDriver: DesktopDriver {
    static let parentID = "com.openai.codex"
    static let childID = "com.openai.sky.dive"
    static let app = URL(fileURLWithPath: "/Applications/ChatGPT.app", isDirectory: true)
    static let child = app.appendingPathComponent("Contents/Resources/Skydive.app", isDirectory: true)
    private var owned: NSRunningApplication?
    private var editor: AXUIElement?
    private var value: String?
    private var pressed = false
    private var launchTime: Date?
    private var submitAttempted = false
    var beforeAction: () throws -> Void = {}

    private static func signed(_ url: URL, _ identifier: String) -> Bool {
        var code: SecStaticCode?
        var rule: SecRequirement?
        let requirement = "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.O] = \"OpenAI OpCo, LLC\""
        let flags = SecCSFlags(rawValue: 0)
        guard SecStaticCodeCreateWithPath(url as CFURL, flags, &code) == errSecSuccess,
              SecRequirementCreateWithString(requirement as CFString, flags, &rule) == errSecSuccess,
              let code, let rule else { return false }
        // Check the installed signed binary without depending on the network or parsing CLI output.
        let checkFlags = SecCSFlags(rawValue: kSecCSDoNotValidateResources)
        return SecStaticCodeCheckValidity(code, checkFlags, rule) == errSecSuccess
    }

    private static var children: [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: childID).filter { !$0.isTerminated }
    }

    private static func parent() throws -> NSRunningApplication {
        let found = NSRunningApplication.runningApplications(withBundleIdentifier: parentID).filter {
            !$0.isTerminated && $0.bundleURL?.resolvingSymlinksInPath() == app.resolvingSymlinksInPath()
        }
        guard found.count == 1, let parent = found.first else { throw DesktopIssue.hostClosed }
        return parent
    }

    private static func desktop() throws {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any],
              session[kCGSessionOnConsoleKey] as? Bool == true,
              (session["CGSSessionScreenIsLocked"] as? Bool) != true,
              let foreground = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
              !["com.apple.loginwindow","com.apple.ScreenSaver.Engine"].contains(foreground)
        else { throw DesktopIssue.desktopLocked }
    }

    func check() throws {
        guard ProcessInfo.processInfo.isOperatingSystemAtLeast(.init(majorVersion: 26, minorVersion: 0,
                                                                   patchVersion: 0)) else {
            throw DesktopIssue.unsupported
        }
        guard Self.signed(Self.app, Self.parentID), Self.signed(Self.child, Self.childID)
        else { throw DesktopIssue.missing }
        guard Self.children.isEmpty else { throw DesktopIssue.alreadyOpen }
        _ = try Self.parent()
        try Self.desktop()
        guard AXIsProcessTrusted() else { throw DesktopIssue.accessibility }
    }

    private func current() throws -> AXUIElement {
        try Self.desktop()
        guard let owned, !owned.isTerminated, Self.children.count == 1,
              Self.children.first == owned else { throw DesktopIssue.unavailable }
        return Access.root(owned)
    }

    private func captureOwnership() throws {
        guard pressed, let start = launchTime else { throw DesktopIssue.launchUncertain }
        try until(6, issue: .launchUncertain) {
            let found = Self.children
            if found.isEmpty { return false }
            guard found.count == 1, let app = found.first, let launched = app.launchDate,
                  launched >= start.addingTimeInterval(-0.1),
                  launched.timeIntervalSince(start) <= 6,
                  app.bundleURL?.resolvingSymlinksInPath() == Self.child.resolvingSymlinksInPath()
            else { throw DesktopIssue.launchUncertain }
            self.owned = app
            return true
        }
    }

    func open() throws {
        try Self.desktop()
        let launcher = try Self.parent()
        let root = Access.root(launcher)
        guard let window = Access.element(root, kAXFocusedWindowAttribute),
              let button = try Access.controls(window).singleButton(["skydive", "open skydive", "打开 skydive"])
        else { throw DesktopIssue.launcherMissing }
        guard Self.children.isEmpty else { throw DesktopIssue.alreadyOpen }
        try beforeAction()
        launchTime = Date()
        guard AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
        else { throw DesktopIssue.launchUncertain }
        pressed = true
        try captureOwnership()
    }

    func fill(_ text: String) throws {
        try until(3, issue: .inputUnavailable) {
            let controls = try Access.controls(self.current())
            if controls.listening { throw DesktopIssue.listening }
            guard !controls.busy, let field = controls.soleEditor,
                  let original = Access.raw(field, kAXValueAttribute) as? String, original.isEmpty else { return false }
            var writable = DarwinBoolean(false)
            try self.beforeAction()
            guard AXUIElementIsAttributeSettable(field, kAXValueAttribute as CFString, &writable) == .success,
                  writable.boolValue,
                  AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, text as CFString) == .success
            else { throw DesktopIssue.inputUnavailable }
            self.editor = field
            self.value = text
            return true
        }
    }

    func send() throws {
        guard !submitAttempted else { throw DesktopIssue.sendUnavailable }
        try until(2, issue: .sendUnavailable) {
            let controls = try Access.controls(self.current())
            if controls.listening { throw DesktopIssue.listening }
            guard !controls.busy, let editor = self.editor, let field = controls.soleEditor,
                  CFEqual(editor, field), let expected = self.value,
                  Access.raw(field, kAXValueAttribute) as? String == expected else {
                throw DesktopIssue.inputUnavailable
            }
            guard let button = controls.singleButton(["send", "send message", "发送", "发送消息"]) else {
                return false
            }
            try self.beforeAction()
            self.submitAttempted = true
            guard AXUIElementPerformAction(button, kAXPressAction as CFString) == .success else {
                throw DesktopIssue.sendUnavailable
            }
            self.value = nil
            return true
        }
    }

    func state() throws -> AgentAction {
        let controls = try Access.controls(current())
        if controls.listening { return .listening }
        if controls.busy { return .busy }
        return controls.soleEditor != nil ? .idle : .missing
    }

    func closeOwned() -> CloseReport {
        guard let owned else {
            // A launch that did not return a verifiable new instance must never close a user session.
            return CloseReport(closed: !pressed && launchTime == nil && Self.children.isEmpty)
        }
        if !owned.isTerminated {
            if let controls = try? Access.controls(Access.root(owned)),
               let button = controls.singleButton(Access.stopNames) {
                _ = AXUIElementPerformAction(button, kAXPressAction as CFString)
            }
            _ = owned.terminate()
        }
        var forced = false
        if !awaitExit(owned, within: 2.5), !owned.isTerminated {
            // The retained NSRunningApplication represents the exact process we launched.
            forced = true
            _ = owned.forceTerminate()
            _ = awaitExit(owned, within: 2)
        }
        pump(0.3)
        return CloseReport(closed: owned.isTerminated && Self.children.isEmpty, forced: forced)
    }

    private func awaitExit(_ instance: NSRunningApplication, within seconds: Double) -> Bool {
        let end = ProcessInfo.processInfo.systemUptime + seconds
        while !instance.isTerminated && ProcessInfo.processInfo.systemUptime < end { pump(0.1) }
        return instance.isTerminated
    }

    private func until(_ seconds: Double, issue: DesktopIssue, check: () throws -> Bool) throws {
        let end = ProcessInfo.processInfo.systemUptime + seconds
        while ProcessInfo.processInfo.systemUptime < end {
            if try check() { return }
            pump(0.12)
        }
        throw issue
    }
}

func pump(_ seconds: TimeInterval) {
    RunLoop.current.run(until: Date(timeIntervalSinceNow: seconds))
}
