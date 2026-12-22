import XCTest

final class NavigationTests: XCTestCase {
    @MainActor
    func testNavigationAndInvalidInvitation() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        let bar = app.tabBars.firstMatch
        XCTAssertTrue(bar.waitForExistence(timeout: 12))

        for destination in ["设备", "工作台", "动态", "助手"] {
            let button = bar.buttons[destination]
            XCTAssertTrue(button.waitForExistence(timeout: 4))
            button.tap()
            XCTAssertTrue(app.navigationBars[destination].waitForExistence(timeout: 5))
        }
        app.navigationBars["助手"].buttons["个人设置"].tap()
        let settings = app.navigationBars["个人设置"]
        XCTAssertTrue(settings.waitForExistence(timeout: 4))
        settings.buttons["完成"].tap()

        bar.buttons["设备"].tap()
        app.navigationBars["设备"].buttons["添加设备"].tap()
        let pairing = app.navigationBars["添加设备"]
        XCTAssertTrue(pairing.waitForExistence(timeout: 5))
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
