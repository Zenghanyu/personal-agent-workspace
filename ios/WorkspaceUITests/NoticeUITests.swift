import XCTest

#if targetEnvironment(simulator)
final class NoticeUITests: XCTestCase {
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
