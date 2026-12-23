import XCTest

final class NavigationTests: XCTestCase {
    #if targetEnvironment(simulator)
    @MainActor func testConnectedLayout() throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Workspace Visual QA"
        else { throw XCTSkip("Use the isolated layout fixture") }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        func capture(_ title: String) {
            let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            image.name = title
            image.lifetime = .keepAlways
            add(image)
        }
        func tab(_ title: String) {
            let control = app.tabBars.firstMatch.buttons[title]
            XCTAssertTrue(control.waitForExistence(timeout: 8), title)
            control.tap()
        }
        XCTAssertTrue(app.buttons["recentHandoff"].waitForExistence(timeout: 12))
        capture("assistant")
        app.buttons["assistantNotifications"].tap()
        XCTAssertTrue(app.navigationBars["通知"].waitForExistence(timeout: 6))
        XCTAssertFalse(app.staticTexts["未配置 Apple 直推"].exists)
        XCTAssertFalse(app.buttons["barkSettings"].exists)
        capture("notifications")
        app.navigationBars["通知"].buttons["关闭"].tap()
        app.buttons["个人设置"].tap()
        XCTAssertTrue(app.navigationBars["个人设置"].waitForExistence(timeout: 6))
        capture("preferences")
        app.navigationBars["个人设置"].buttons["完成"].tap()
        tab("设备")
        XCTAssertTrue(app.navigationBars["设备"].waitForExistence(timeout: 6))
        capture("devices")
        tab("工作台")
        XCTAssertTrue(app.buttons["workspaceTerminal"].waitForExistence(timeout: 6))
        XCTAssertTrue(app.buttons["workspaceTerminal"].isHittable)
        XCTAssertFalse(app.buttons["网页预览"].exists)
        capture("workspace")
        let sessions = app.buttons["workspaceSessions"]
        XCTAssertTrue(sessions.isHittable)
        sessions.tap()
        XCTAssertTrue(app.navigationBars["智能体会话"].waitForExistence(timeout: 6))
        XCTAssertTrue(app.buttons["recentSessionStep"].firstMatch.waitForExistence(timeout: 6))
        capture("tools")
        app.navigationBars["智能体会话"].buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["工作台"].waitForExistence(timeout: 5))
        tab("动态")
        XCTAssertTrue(app.buttons["会话"].waitForExistence(timeout: 6))
        capture("tasks")
        app.buttons["会话"].tap()
        XCTAssertTrue(app.buttons["recentSessionStep"].firstMatch.waitForExistence(timeout: 6))
        XCTAssertFalse(app.staticTexts["命令不可用"].exists)
        capture("sessions")
        tab("助手")
    }
    #endif
    @MainActor
    func testWelcomeAndCapabilitiesWithoutNetwork() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-workspace.assistantName", "", "-workspace.pairedDevices.v1", "<5b5d>",
                               "-workspace.currentThread", "<7b7d>"]
        app.launch()
        XCTAssertTrue(app.staticTexts["firstGreeting"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.navigationBars["Link"].exists)
        XCTAssertTrue(app.buttons["startPairing"].isHittable)
        XCTAssertFalse(app.buttons["intro.terminal"].exists)
        XCTAssertFalse(app.staticTexts["我能帮你做什么"].exists)
        XCTAssertFalse(app.buttons["新对话"].exists)
        app.buttons["nameAssistant"].tap()
        let input = app.textFields["assistantName"]
        XCTAssertTrue(input.waitForExistence(timeout: 4))
        XCTAssertFalse(app.buttons["saveAssistantName"].isEnabled)
        input.tap()
        input.typeText("Orbit")
        XCTAssertTrue(app.buttons["saveAssistantName"].isEnabled)
        app.buttons["取消"].tap()
        XCTAssertTrue(app.navigationBars["Link"].waitForExistence(timeout: 4))
    }

    @MainActor
    func testAssistantKeyboardDismissal() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        // Argument-domain preferences disappear when the test process exits. No keys or live pairing.
        let device: [String: Any] = [
            "id": "local", "name": "Local Test", "role": "primary", "platform": "Darwin",
            "client": "keyboard", "grants": ["sessions"], "tags": [], "group": "",
            "address": ["endpoint": "https://127.0.0.1:17443", "pin": String(repeating: "b", count: 64)]
        ]
        let data = try JSONSerialization.data(withJSONObject: [device])
        app.launchArguments = ["-workspace.pairedDevices.v1", "<" + data.map { String(format: "%02x", $0) }.joined() + ">"]
        app.launch()
        checkTapOutside(app, fieldID: "prompt")
        app.navigationBars.firstMatch.buttons["个人设置"].tap()
        XCTAssertTrue(app.navigationBars["个人设置"].waitForExistence(timeout: 4))
    }

    @MainActor
    func testDirectChatKeyboardDismissal() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        let preferences = app.navigationBars.firstMatch.buttons["个人设置"]
        XCTAssertTrue(preferences.waitForExistence(timeout: 8))
        preferences.tap()
        app.buttons["直连 OpenClaw 网关"].tap()
        checkTapOutside(app, fieldID: "directPrompt")
    }

    @MainActor
    private func checkTapOutside(_ app: XCUIApplication, fieldID: String) {
        let field = app.descendants(matching: .any).matching(identifier: fieldID).firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 8))
        field.tap()
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        field.typeText("draft")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.025, dy: 0.22)).tap()
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 4))
        XCTAssertEqual(field.value as? String, "draft")
        field.tap()
        XCTAssertTrue(keyboard.waitForExistence(timeout: 4))
        field.typeText("2")
        // UIKit puts the caret at the tapped position when refocusing.
        let edited = field.value as? String
        XCTAssertEqual(edited?.count, 6)
        XCTAssertEqual(edited?.replacingOccurrences(of: "2", with: ""), "draft")
    }

    @MainActor
    func testNavigationAndInvalidInvitation() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-workspace.assistantName", "Link"]
        app.launch()
        let bar = app.tabBars.firstMatch
        XCTAssertTrue(bar.waitForExistence(timeout: 12))

        for destination in ["设备", "工作台", "动态", "助手"] {
            let button = bar.buttons[destination]
            XCTAssertTrue(button.waitForExistence(timeout: 4))
            button.tap()
            XCTAssertTrue(app.navigationBars[destination == "助手" ? "Link" : destination].waitForExistence(timeout: 5))
        }
        app.navigationBars.firstMatch.buttons["个人设置"].tap()
        let settings = app.navigationBars["个人设置"]
        XCTAssertTrue(settings.waitForExistence(timeout: 4))
        settings.buttons["完成"].tap()

        bar.buttons["设备"].tap()
        app.navigationBars["设备"].buttons["添加设备"].tap()
        let pairing = app.navigationBars["添加设备"]
        XCTAssertTrue(pairing.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["在电脑上打开 Workspace"].waitForExistence(timeout: 3))
        let instructions = app.buttons["VPS 或命令行配对"]
        XCTAssertTrue(instructions.waitForExistence(timeout: 3))
        instructions.tap()
        XCTAssertTrue(app.staticTexts["python -m device invite"].waitForExistence(timeout: 3))
        instructions.tap()
        let field = app.secureTextFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 4))
        let confirm = app.buttons["确认配对"]
        XCTAssertFalse(confirm.isEnabled)
        field.tap()
        field.typeText("123")
        XCTAssertTrue(confirm.isEnabled)
        confirm.tap()
        let error = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "配对信息不完整")).firstMatch
        XCTAssertTrue(error.waitForExistence(timeout: 4))
        pairing.buttons["取消"].tap()
        XCTAssertTrue(app.navigationBars["设备"].waitForExistence(timeout: 4))
    }
}
