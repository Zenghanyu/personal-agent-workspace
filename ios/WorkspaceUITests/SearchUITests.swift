import XCTest

#if targetEnvironment(simulator)
final class SearchUITests: XCTestCase {
    private var app: XCUIApplication!
    @MainActor private func open(_ name: String) throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == name else {
            throw XCTSkip("Dedicated local fixture required")
        }
        continueAfterFailure = false
        app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout:10))
        app.tabBars.firstMatch.buttons["助手"].tap()
        for button in ["新对话","assistantNotifications","renameAssistant","globalSearch"] {
            XCTAssertTrue(app.buttons[button].firstMatch.waitForExistence(timeout:5), button)
            XCTAssertTrue(app.buttons[button].firstMatch.isHittable, button)
        }
    }
    @MainActor private func hit(_ text: String) -> XCUIElement {
        let button = app.buttons.matching(NSPredicate(format:"label CONTAINS %@", text)).firstMatch
        XCTAssertTrue(button.waitForExistence(timeout:10), text)
        return button
    }
    @MainActor private func search(_ phrase: String, from entry: String = "globalSearch") {
        app.buttons[entry].tap()
        let field = app.textFields["workspaceQuery"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout:6))
        field.tap()
        field.typeText(phrase + "\n")
    }

    @MainActor func testFindFileAndDeviceWithoutDisturbingDraft() throws {
        try open("Workspace Cache QA")
        let prompt = app.descendants(matching:.any).matching(identifier:"prompt").firstMatch
        prompt.tap()
        prompt.typeText("private draft")
        search("files Relay")
        hit("Workspace-Relay.txt").tap()
        XCTAssertTrue(app.buttons["下载到本机"].waitForExistence(timeout:8))
        app.navigationBars.buttons.element(boundBy:0).tap()
        app.buttons["closeSearch"].firstMatch.tap()
        XCTAssertTrue(prompt.waitForExistence(timeout:4))
        XCTAssertEqual(prompt.value as? String, "private draft")
        app.tabBars.firstMatch.buttons["动态"].tap()
        search("devices QA VPS", from: "activitySearch")
        hit("QA VPS").tap()
        XCTAssertTrue(app.staticTexts["连接地址"].waitForExistence(timeout:5))
    }

    @MainActor func testProjectAndSessionOnlyNavigate() throws {
        try open("Workspace Output QA")
        app.tabBars.firstMatch.buttons["工作台"].tap()
        let project = app.buttons["projectOverview.QA"]
        XCTAssertTrue(project.waitForExistence(timeout:10))
        project.tap()
        XCTAssertTrue(app.textFields["workspaceQuery"].waitForExistence(timeout:5))
        let session = app.buttons["filter.会话"]
        if !session.isHittable { app.buttons["filter.文件"].swipeLeft() }
        session.tap()
        hit("可接续").tap()
        XCTAssertTrue(app.buttons["globalSearch"].waitForExistence(timeout:6))
        XCTAssertFalse(app.buttons["取消任务"].exists)
        XCTAssertFalse(app.buttons["确认执行"].exists)
        search("tasks OMP")
        hit("Continue OMP").tap()
        XCTAssertTrue(app.buttons["taskDelivery"].firstMatch.waitForExistence(timeout:8))
    }
}
#endif
