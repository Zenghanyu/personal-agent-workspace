import XCTest

#if targetEnvironment(simulator)
final class ReplyUITests: XCTestCase {
    @MainActor
    private func simulator() throws -> XCUIApplication {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Workspace Reply QA" else {
            throw XCTSkip("Use a dedicated simulator and disposable chat fixture")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        return app
    }

    @MainActor
    func testNamePersistsAndCanBeReset() throws {
        let app = try simulator()
        let title = app.buttons["renameAssistant"]
        XCTAssertTrue(title.waitForExistence(timeout: 8))
        title.tap()
        let input = app.textFields["assistantName"]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        input.tap()
        if let name = input.value as? String {
            input.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: name.count))
        }
        input.typeText("Orbit")
        app.buttons["saveAssistantName"].tap()
        XCTAssertTrue(app.navigationBars["Orbit"].waitForExistence(timeout: 6))
        app.terminate()
        app.launch()
        XCTAssertTrue(app.navigationBars["Orbit"].waitForExistence(timeout: 8))
        title.tap()
        app.buttons["恢复默认名字 Link"].tap()
        XCTAssertTrue(app.navigationBars["Link"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testReplySequence() throws {
        let app = try simulator()
        let tabs = app.tabBars.firstMatch
        XCTAssertTrue(tabs.waitForExistence(timeout: 8))
        tabs.buttons["设备"].tap()
        let marker = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Workspace Reply QA")).firstMatch
        guard marker.waitForExistence(timeout: 3) else { throw XCTSkip("Requires a disposable loopback gateway") }
        tabs.buttons["助手"].tap()
        app.buttons["新对话"].tap()
        let field = app.descendants(matching: .any).matching(identifier: "prompt").firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("Weekend")
        app.buttons["发送"].tap()
        let track = app.buttons["taskTimeline"].firstMatch
        XCTAssertTrue(track.waitForExistence(timeout: 6))
        XCTAssertTrue(app.staticTexts["处理思路"].waitForExistence(timeout: 6))
        screenshot("公开进度")
        let copy = app.buttons["copyReply"].firstMatch
        XCTAssertTrue(copy.waitForExistence(timeout: 12))
        let answer = app.staticTexts["replyText"].firstMatch
        XCTAssertFalse(answer.label.contains("private-stub"))
        XCTAssertFalse(answer.label.contains("<outline>"))
        XCTAssertTrue(answer.label.contains("看日落"))
        let status = app.descendants(matching: .any).matching(identifier: "replyComplete").firstMatch
        let retry = app.buttons["regenerateReply"].firstMatch
        XCTAssertGreaterThanOrEqual(status.frame.minY, answer.frame.maxY)
        XCTAssertEqual(copy.frame.midY, status.frame.midY, accuracy: 2)
        XCTAssertEqual(retry.frame.midY, status.frame.midY, accuracy: 2)
        screenshot("回答和操作栏")
        copy.tap()
        XCTAssertEqual(copy.label, "已复制")
        track.tap()
        XCTAssertTrue(app.staticTexts["处理思路"].waitForExistence(timeout: 4))
        track.tap()
        field.tap()
        field.typeText("draft")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.23)).tap()
        retry.doubleTap()
        XCTAssertTrue(app.buttons["取消任务"].waitForExistence(timeout: 5))
        XCTAssertFalse(retry.isEnabled)
        XCTAssertTrue(app.buttons.matching(identifier: "copyReply").element(boundBy: 1).waitForExistence(timeout: 12))
        XCTAssertEqual(field.value as? String, "draft")
        XCTAssertEqual(app.buttons.matching(identifier: "copyReply").count, 2)
        screenshot("保留原回答和草稿")
        app.terminate()
        app.launchArguments = ["-workspace.assistantName", ""]
        app.launch()
        let intro = app.buttons["meetLink"]
        XCTAssertTrue(intro.waitForExistence(timeout: 8))
        intro.tap()
        XCTAssertTrue(app.staticTexts["firstGreeting"].waitForExistence(timeout: 4))
        app.buttons["关闭"].tap()
        XCTAssertTrue(copy.waitForExistence(timeout: 5))
    }

    @MainActor
    private func screenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
#endif
