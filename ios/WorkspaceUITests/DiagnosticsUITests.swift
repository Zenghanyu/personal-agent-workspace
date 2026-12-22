import XCTest

#if targetEnvironment(simulator)
final class DiagnosticsUITests: XCTestCase {
    @MainActor func testServiceLogAndReviewedSummary() throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Workspace Tools QA" else {
            throw XCTSkip("Dedicated synthetic diagnostic node required")
        }
        let app = XCUIApplication()
        continueAfterFailure = false
        app.launch()
        let bar = app.tabBars.firstMatch
        XCTAssertTrue(bar.waitForExistence(timeout:10))
        bar.buttons["工作台"].tap()
        let health = app.buttons["运行状态"].firstMatch
        XCTAssertTrue(health.waitForExistence(timeout:10))
        health.tap()
        XCTAssertTrue(app.staticTexts["SampleOne"].waitForExistence(timeout:10))
        app.buttons["内存"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["SampleTwo"].exists)
        app.buttons["viewMonitorLog.Health"].tap()
        let logs = app.staticTexts["monitorLogText"].firstMatch
        XCTAssertTrue(logs.waitForExistence(timeout:6))
        XCTAssertTrue(logs.label.contains("[已隐藏敏感内容]"))
        XCTAssertFalse(logs.label.contains("should be hidden"))
        app.navigationBars.buttons.element(boundBy:0).tap()
        app.buttons["请助手分析"].firstMatch.tap()
        let review = app.buttons["发送摘要"].firstMatch
        XCTAssertTrue(review.waitForExistence(timeout:6))
        XCTAssertFalse(app.staticTexts["internal sample"].exists)
        app.buttons["取消"].firstMatch.tap()
        XCTAssertTrue(app.buttons["请助手分析"].waitForExistence(timeout:5))
        app.buttons["请助手分析"].firstMatch.tap()
        XCTAssertTrue(review.waitForExistence(timeout:5))
        review.tap()
        let verified = app.staticTexts.matching(NSPredicate(format:"label CONTAINS %@", "摘要检查通过")).firstMatch
        XCTAssertTrue(verified.waitForExistence(timeout:15))
        XCTAssertTrue(bar.buttons["助手"].isSelected)
    }
}
#endif
