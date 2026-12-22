import XCTest

#if targetEnvironment(simulator)
final class ExecutionRulesUITests: XCTestCase {
    @MainActor func testProjectAutomaticAndAskOnce() throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Workspace Output QA" else {
            throw XCTSkip("Dedicated OMP fixture required")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        func tap(_ name: String) {
            let control = app.buttons[name].firstMatch
            XCTAssertTrue(control.waitForExistence(timeout:7), name)
            control.tap()
        }
        func ask(_ question: String) {
            tap("新对话")
            let prompt = app.descendants(matching:.any).matching(identifier:"prompt").firstMatch
            XCTAssertTrue(prompt.waitForExistence(timeout:5))
            prompt.tap()
            prompt.typeText(question)
            tap("发送")
        }
        let bar = app.tabBars.firstMatch
        XCTAssertTrue(bar.waitForExistence(timeout:10))
        bar.buttons["助手"].tap()
        tap("个人设置")
        let choice = app.buttons.matching(NSPredicate(format:"label BEGINSWITH %@", "自定义")).firstMatch
        XCTAssertTrue(choice.waitForExistence(timeout:5))
        choice.tap()
        tap("executionRules")
        tap("automaticRule.resume")
        tap("先确认")
        tap("automaticRule.QA")
        tap("自动执行")
        app.navigationBars.buttons.firstMatch.tap()
        tap("完成")
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["executionMode"].waitForExistence(timeout:7))
        XCTAssertTrue(app.buttons["executionMode"].label.contains("自定义"))
        ask("Continue OMP QA project override report")
        XCTAssertTrue(app.buttons["taskDelivery"].firstMatch.waitForExistence(timeout:15))
        XCTAssertFalse(app.buttons["确认执行"].exists)
        tap("executionMode")
        tap("仅下一条先确认")
        let prompt = app.descendants(matching:.any).matching(identifier:"prompt").firstMatch
        prompt.tap()
        prompt.typeText("Check output again")
        tap("发送")
        XCTAssertTrue(app.buttons["确认执行"].waitForExistence(timeout:10))
        XCTAssertTrue(app.buttons["executionMode"].label.contains("自定义"))
        tap("取消任务")
        XCTAssertTrue(app.buttons["确认执行"].waitForNonExistence(timeout:6))
        tap("个人设置")
        tap("executionRules")
        tap("清除这台设备的规则")
        tap("清除规则")
        app.navigationBars.buttons.firstMatch.tap()
        let auto = app.buttons.matching(NSPredicate(format:"label BEGINSWITH %@", "自主模式")).firstMatch
        XCTAssertTrue(auto.waitForExistence(timeout:5))
        auto.tap()
        tap("完成")
    }
}
#endif
