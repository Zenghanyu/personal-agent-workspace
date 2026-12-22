import ApplicationServices
import AppKit

struct Access {
    static let stopNames: Set<String> = ["stop", "stop action", "stop working", "停止", "停止操作", "停止工作"]
    static let listeningNames: Set<String> = ["stop listening", "end voice", "end voice session", "停止聆听",
                                              "停止收听", "停止监听", "结束语音", "结束语音对话"]
    var buttons: [(String, AXUIElement)] = []
    var fields: [AXUIElement] = []

    var busy: Bool { buttons.contains { Self.stopNames.contains($0.0) } }
    var listening: Bool { buttons.contains { Self.listeningNames.contains($0.0) } }
    var soleEditor: AXUIElement? { fields.count == 1 ? fields.first : nil }

    func singleButton(_ names: Set<String>) -> AXUIElement? {
        let matches = buttons.filter { names.contains($0.0) }
        return matches.count == 1 ? matches.first?.1 : nil
    }

    static func root(_ app: NSRunningApplication) -> AXUIElement {
        let object = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(object, 0.4)
        return object
    }

    static func raw(_ item: AXUIElement, _ name: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(item, name as CFString, &result) == .success else { return nil }
        return result
    }

    static func element(_ item: AXUIElement, _ name: String) -> AXUIElement? {
        guard let object = raw(item, name), CFGetTypeID(object) == AXUIElementGetTypeID() else { return nil }
        return (object as! AXUIElement)
    }

    static func controls(_ root: AXUIElement) throws -> Access {
        let start = ProcessInfo.processInfo.systemUptime
        var controls = Access()
        var objects: [AXUIElement] = [root]
        var index = 0
        var pid: pid_t = -1
        guard AXUIElementGetPid(root, &pid) == .success, pid > 0 else { throw DesktopIssue.unavailable }
        while index < objects.count {
            guard objects.count <= 650, ProcessInfo.processInfo.systemUptime - start < 1.5 else {
                throw DesktopIssue.unavailable
            }
            let item = objects[index]
            index += 1
            var owner: pid_t = -1
            guard AXUIElementGetPid(item, &owner) == .success, pid == owner,
                  let role = raw(item, kAXRoleAttribute) as? String else { continue }
            // No reading message text, web documents, menus, password fields or clipboard.
            if [kAXMenuBarRole, kAXMenuRole, kAXStaticTextRole, "AXWebArea"].contains(role) { continue }
            if (raw(item, "AXHidden") as? Bool) == true { continue }
            if role == kAXButtonRole {
                guard (raw(item, kAXEnabledAttribute) as? Bool) == true else { continue }
                for key in [kAXTitleAttribute, kAXDescriptionAttribute] {
                    let name = (raw(item, key) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if !name.isEmpty {
                        controls.buttons.append((name.lowercased(),item))
                        break
                    }
                }
            } else if role == kAXTextFieldRole || role == kAXTextAreaRole {
                if (raw(item, kAXSubroleAttribute) as? String) != kAXSecureTextFieldSubrole,
                   (raw(item, kAXEnabledAttribute) as? Bool) == true {
                    controls.fields.append(item)
                }
            } else if let children = raw(item, kAXChildrenAttribute) as? [AXUIElement] {
                objects.append(contentsOf: children)
            }
        }
        return controls
    }
}
