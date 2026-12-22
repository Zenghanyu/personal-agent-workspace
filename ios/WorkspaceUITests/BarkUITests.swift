import XCTest

#if targetEnvironment(simulator)
final class BarkUITests: XCTestCase {
    @MainActor
    private func openWorkspaceIfAsked(_ app: XCUIApplication, timeout: TimeInterval) {
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let selector = NSPredicate(format: "label IN %@", ["Open", "打开"])
        let open = system.alerts.buttons.matching(selector).firstMatch
        if open.waitForExistence(timeout: timeout) { open.tap(); return }
        let local = app.alerts.buttons.matching(selector).firstMatch
        if local.exists { local.tap() }
    }

    @MainActor
    func testColdPlanNotificationOpensBlockedStepsWithoutRetry() throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Workspace Plan Alerts QA" else {
            throw XCTSkip("Only run with the dedicated plan notification fixture")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        let bar = app.tabBars.firstMatch
        func item(_ id: String) -> XCUIElement {
            app.descendants(matching: .any).matching(identifier: id).firstMatch
        }
        func tap(_ id: String) {
            let field = item(id)
            XCTAssertTrue(field.waitForExistence(timeout: 10), id)
            if !field.isHittable { app.swipeUp() }
            field.tap()
        }
        func check(_ id: String, _ text: String, timeout: TimeInterval = 16) {
            let rule = NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", text, text)
            let test = XCTNSPredicateExpectation(predicate: rule, object: item(id))
            XCTAssertEqual(XCTWaiter.wait(for: [test], timeout: timeout), .completed, text)
        }
        app.launch()
        XCTAssertTrue(bar.waitForExistence(timeout: 8))
        bar.buttons["助手"].tap()
        tap("assistantNotifications")
        tap("barkSettings")
        tap("barkDevice")
        tap("Plan Host QA")
        if app.secureTextFields["barkKey"].waitForExistence(timeout: 3) {
            tap("barkKey")
            app.secureTextFields["barkKey"].typeText("simulatedDeviceKey")
            tap("barkTest")
            openWorkspaceIfAsked(app, timeout: 5)
            check("barkMessage", "已开启 Bark 后台提醒")
        }
        tap("barkPlans")
        tap("仅受阻和到期")
        check("barkPlans", "仅受阻和到期")
        check("barkResults", "关闭")
        app.terminate()
        app.launch()
        XCTAssertTrue(bar.waitForExistence(timeout: 8))
        bar.buttons["动态"].tap()
        tap("协作")
        tap("newPlan")
        tap("planPrompt")
        item("planPrompt").typeText("OMP slow fail then OpenClaw report")
        tap("suggestPlan")
        XCTAssertTrue(item("draftStep1").waitForExistence(timeout: 6))
        let title = "Signal" + UUID().uuidString.prefix(6)
        tap("planTitle")
        item("planTitle").typeText(String(title))
        tap("reviewPlan")
        tap("startPlan")
        check("stepState0", "执行中")
        app.terminate()
        openWorkspaceIfAsked(app, timeout: 26)
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 18))
        check("planStage", "需要处理")
        XCTAssertTrue(bar.buttons["动态"].isSelected)
        XCTAssertTrue(app.staticTexts[String(title)].exists)
        check("stepState1", "前置步骤未完成")
        XCTAssertFalse(item("openStep1").exists)
        XCTAssertTrue(item("retryStep0").exists)
        tap("cancelPlan")
        tap("取消整个计划")
        check("planStage", "已取消")
        XCTAssertFalse(item("retryStep0").exists)
    }

    @MainActor
    func testIsolatedBarkReturn() throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Workspace Alerts QA" else {
            throw XCTSkip("Only run with the dedicated Bark loopback fixture")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        openWorkspaceIfAsked(app, timeout: 1)
        let bar = app.tabBars.firstMatch
        XCTAssertTrue(bar.waitForExistence(timeout: 10))
        bar.buttons["设备"].tap()
        let fixture = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Workspace Alert QA")).firstMatch
        guard fixture.waitForExistence(timeout: 5) else { throw XCTSkip("Missing the local QA node") }
        bar.buttons["助手"].tap()
        app.buttons["assistantNotifications"].tap()
        let link = app.descendants(matching: .any).matching(identifier: "barkSettings").firstMatch
        XCTAssertTrue(link.waitForExistence(timeout: 5))
        link.tap()
        let key = app.secureTextFields["barkKey"]
        XCTAssertTrue(key.waitForExistence(timeout: 7))
        key.tap()
        key.typeText("YOUR_KEY")
        let test = app.buttons["barkTest"]
        XCTAssertFalse(test.isEnabled)
        let placeholder = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "YOUR_KEY 是示例")).firstMatch
        XCTAssertTrue(placeholder.waitForExistence(timeout: 3))
        app.buttons["barkClear"].tap()
        key.tap()
        key.typeText("curl -X GET 'https://api.day.app/simulatedDeviceKey/title/body?group=example&ttl=600'")
        XCTAssertTrue(test.isEnabled)
        test.tap()
        openWorkspaceIfAsked(app, timeout: 5)
        let bound = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "已开启 Bark 后台提醒")).firstMatch
        XCTAssertTrue(bound.waitForExistence(timeout: 12))
        XCUIDevice.shared.press(.home)
        openWorkspaceIfAsked(app, timeout: 15)
        XCTAssertTrue(app.staticTexts["Bark 模拟提问"].waitForExistence(timeout: 32))
        XCTAssertTrue(bar.buttons["助手"].isSelected)
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        XCTAssertFalse(system.staticTexts["助手有问题想问你"].exists)
        let field = app.descendants(matching: .any).matching(identifier:"reviewAnswer").firstMatch
        field.tap()
        field.typeText("Swift")
        app.buttons["发送回答"].tap()
        openWorkspaceIfAsked(app, timeout: 5)
        XCTAssertTrue(app.staticTexts["电脑端已读取回答。"].waitForExistence(timeout: 12))
        XCTAssertFalse(app.staticTexts["private"].exists)
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "reviewAnswer").firstMatch.exists)
        XCTAssertFalse(app.buttons["发送回答"].exists)
        XCTAssertFalse(app.buttons["允许本次操作"].exists)
    }
}
#endif
