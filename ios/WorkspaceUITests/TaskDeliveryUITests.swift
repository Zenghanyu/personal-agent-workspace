import XCTest

#if targetEnvironment(simulator)
final class TaskDeliveryUITests: XCTestCase {
    @MainActor func testResumeAndOpenTaskOutput() throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Workspace Output QA" else {
            throw XCTSkip("Only run with the disposable output fixture")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        let bar = app.tabBars.firstMatch
        XCTAssertTrue(bar.waitForExistence(timeout: 10))
        bar.buttons["设备"].tap()
        let source = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Workspace Output QA")).firstMatch
        guard source.waitForExistence(timeout: 5) else { throw XCTSkip("Requires a paired test node") }
        bar.buttons["助手"].tap()
        app.buttons["新对话"].tap()
        let field = app.descendants(matching: .any).matching(identifier: "prompt").firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("Continue OMP QA and deliver report")
        app.buttons["发送"].tap()
        let file = app.buttons["taskDelivery"].firstMatch
        XCTAssertTrue(file.waitForExistence(timeout: 14))
        XCTAssertTrue(file.label.contains("项目报告.txt"))
        XCTAssertTrue(file.label.contains("QA · OMP"))
        file.tap()
        XCTAssertTrue(app.staticTexts["文件已校验"].waitForExistence(timeout: 8))
        for (identifier, expected) in [("deliveryProject", "QA"), ("deliveryTool", "OMP")] {
            let row = app.descendants(matching: .any).matching(identifier: identifier).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 3))
            XCTAssertTrue(row.label.contains(expected) || (row.value as? String)?.contains(expected) == true,
                          row.debugDescription)
        }
        XCTAssertTrue(app.buttons["预览"].exists)
        app.buttons["关闭"].firstMatch.tap()
        XCTAssertTrue(file.waitForExistence(timeout: 5))
        app.terminate()
        app.launch()
        XCTAssertTrue(file.waitForExistence(timeout: 10))
        XCTAssertTrue(file.label.contains("项目报告.txt"))
    }
}
#endif
