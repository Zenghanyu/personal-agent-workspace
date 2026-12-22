import XCTest

#if targetEnvironment(simulator)
final class NoticeUITests: XCTestCase {
    @MainActor
    func testRecoverLostAnswerAndApprovalReceipts() throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Workspace Alerts QA" else {
            throw XCTSkip("Requires the disposable review recovery service")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        let banner = app.buttons["reviewBanner"]
        guard banner.waitForExistence(timeout: 12), banner.label.contains("Workspace Alert QA") else {
            throw XCTSkip("Dedicated alert fixture not connected")
        }
        banner.tap()
        let recheck = app.buttons["recheckReview"]
        XCTAssertTrue(recheck.waitForExistence(timeout: 12))
        XCTAssertFalse(app.buttons["发送回答"].exists)
        XCTAssertFalse(app.buttons["拒绝"].exists)
        recheck.tap()
        XCTAssertTrue(app.staticTexts["核对回答送达"].waitForExistence(timeout: 6))
        let field = app.descendants(matching: .any).matching(identifier: "reviewAnswer").firstMatch
        field.tap()
        field.typeText("Swift")
        app.buttons["发送回答"].tap()
        let retry = app.staticTexts["设备尚未记录决定，请重新核对后提交。"]
        XCTAssertTrue(retry.waitForExistence(timeout: 12))
        XCTAssertEqual(field.value as? String, "Swift")
        XCTAssertTrue(app.buttons["发送回答"].isEnabled)
        app.buttons["发送回答"].tap()
        let saved = app.staticTexts["设备已保存决定，等待电脑端读取。"]
        XCTAssertTrue(saved.waitForExistence(timeout: 6))
        XCTAssertFalse(app.buttons["发送回答"].exists)
        XCTAssertFalse(field.exists)
        XCTAssertTrue(app.staticTexts["电脑端已读取回答。"].waitForExistence(timeout: 12))
        XCTAssertFalse(app.staticTexts["合成格式"].exists)
        app.buttons["backToChat"].tap()
        XCTAssertTrue(banner.waitForExistence(timeout: 12))
        banner.tap()
        XCTAssertTrue(app.staticTexts["核对批准送达"].waitForExistence(timeout: 8))
        app.buttons["允许本次操作"].tap()
        app.buttons["仅允许这一次"].firstMatch.tap()
        XCTAssertTrue(saved.waitForExistence(timeout: 6))
        XCTAssertFalse(app.buttons["允许本次操作"].exists)
        XCTAssertFalse(app.buttons["拒绝"].exists)
        XCTAssertTrue(app.staticTexts["电脑端已读取单次批准。执行结果请查看原任务。"].waitForExistence(timeout: 12))
        XCTAssertFalse(app.staticTexts["Simulated only"].exists)
        app.buttons["backToChat"].tap()
        app.tabBars.firstMatch.buttons["动态"].tap()
        app.segmentedControls.buttons["待处理"].tap()
        let history = app.buttons.matching(identifier: "reviewHistory").firstMatch
        XCTAssertTrue(history.waitForExistence(timeout: 8))
        history.tap()
        XCTAssertTrue(app.staticTexts["电脑端已读取单次批准。执行结果请查看原任务。"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["允许本次操作"].exists)
        XCTAssertFalse(app.buttons["拒绝"].exists)
    }

    @MainActor
    func testNotificationPreferences() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        let bell = app.buttons["assistantNotifications"]
        XCTAssertTrue(bell.waitForExistence(timeout: 8))
        bell.tap()
        XCTAssertTrue(app.navigationBars["通知"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.switches["enableNotices"].exists || app.buttons["在 iPhone 设置中允许通知"].exists)
        app.navigationBars["通知"].buttons["关闭"].tap()
        XCTAssertTrue(app.buttons["renameAssistant"].waitForExistence(timeout: 3))
    }

    @MainActor
    func testIsolatedNotificationRoundTrip() throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Workspace Alerts QA" else {
            throw XCTSkip("Only run this test on the dedicated Workspace Alerts QA simulator")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        let bar = app.tabBars.firstMatch
        XCTAssertTrue(bar.waitForExistence(timeout: 10))
        bar.buttons["设备"].tap()
        let marker = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Workspace Alert QA")).firstMatch
        guard marker.waitForExistence(timeout: 3) else { throw XCTSkip("Requires the disposable loopback alert fixture") }
        bar.buttons["助手"].tap()
        app.buttons["assistantNotifications"].tap()
        let preferences = app.navigationBars["通知"]
        XCTAssertTrue(preferences.waitForExistence(timeout: 4))
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let alerts = app.switches["enableNotices"].firstMatch
        XCTAssertTrue(alerts.exists)
        if alerts.value as? String != "1" {
            alerts.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
            let allow = system.buttons.matching(NSPredicate(format: "label IN %@", ["Allow", "允许"])).firstMatch
            if allow.waitForExistence(timeout: 4) { allow.tap() }
        }
        preferences.buttons["关闭"].tap()
        let field = app.descendants(matching: .any).matching(identifier: "prompt").firstMatch
        field.tap()
        field.typeText("draft")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.23)).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 4))
        bar.buttons["动态"].tap()
        let question = system.staticTexts["助手有问题想问你"].firstMatch
        XCTAssertTrue(question.waitForExistence(timeout: 35))
        question.tap()
        XCTAssertTrue(app.staticTexts["测试问题"].waitForExistence(timeout: 10))
        XCTAssertTrue(bar.buttons["助手"].isSelected)
        let answer = app.descendants(matching: .any).matching(identifier: "reviewAnswer").firstMatch
        answer.tap()
        answer.typeText("Swift")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.23)).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 4))
        app.buttons["发送回答"].tap()
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertEqual(field.value as? String, "draft")
        let banner = app.buttons["reviewBanner"]
        XCTAssertTrue(banner.waitForExistence(timeout: 20))
        banner.tap()
        XCTAssertTrue(app.staticTexts["git status"].waitForExistence(timeout: 6))
        app.buttons["允许本次操作"].tap()
        app.buttons["仅允许这一次"].firstMatch.tap()
        XCTAssertTrue(field.waitForExistence(timeout: 6))
        XCUIDevice.shared.press(.home)
        let remote = system.staticTexts["Workspace 模拟远程提醒"].firstMatch
        XCTAssertTrue(remote.waitForExistence(timeout: 30))
        remote.tap()
        XCTAssertTrue(app.staticTexts["只读核对"].waitForExistence(timeout: 10))
        XCTAssertTrue(bar.buttons["助手"].isSelected)
        app.buttons["拒绝"].tap()
        XCTAssertTrue(field.waitForExistence(timeout: 6))
        XCTAssertEqual(field.value as? String, "draft")
    }
}
#endif
