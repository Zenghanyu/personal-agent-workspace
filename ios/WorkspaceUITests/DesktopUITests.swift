import XCTest

#if targetEnvironment(simulator)
@MainActor
final class DesktopUITests: XCTestCase {
    private let app = XCUIApplication()
    private func element(_ id: String) -> XCUIElement {
        app.descendants(matching:.any).matching(identifier:id).firstMatch
    }
    private func tap(_ name:String) {
        let entry = app.buttons[name].firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout:8),name)
        entry.tap()
    }
    private func wait(_ id:String, _ value:String) {
        let match = XCTNSPredicateExpectation(predicate:NSPredicate(format:"label CONTAINS %@",value),
                                               object:element(id))
        XCTAssertEqual(XCTWaiter.wait(for:[match],timeout:12),.completed,value)
    }
    private func prepare() {
        tap("openDesktopHelper")
        let reason = element("desktopReason-windowOnly")
        XCTAssertTrue(reason.waitForExistence(timeout:6))
        XCTAssertFalse(app.buttons["reviewDesktop"].isEnabled)
        reason.tap()
        let text = element("desktopPrompt")
        text.tap()
        text.typeText("hold a sample")
        tap("reviewDesktop")
        let dialog = app.buttons.matching(NSPredicate(format:"label BEGINSWITH %@","仅允许本次")).firstMatch
        XCTAssertTrue(dialog.waitForExistence(timeout:5))
        dialog.tap()
        wait("desktopPhase","正在操作")
    }

    func testStopTakeoverAndReconcileExit() throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Workspace Desktop QA" else {
            throw XCTSkip("Use a dedicated GUI stub and synthetic screen")
        }
        continueAfterFailure = false
        app.launch()
        let bar = app.tabBars.firstMatch
        XCTAssertTrue(bar.waitForExistence(timeout:10))
        bar.buttons["工作台"].tap()
        tap("实时屏幕")
        let display = app.buttons.matching(NSPredicate(format:"label CONTAINS %@","主显示器")).firstMatch
        XCTAssertTrue(display.waitForExistence(timeout:6))
        display.tap()
        prepare()
        tap("desktopTakeover")
        wait("desktopResult","已核实退出")
        XCTAssertTrue(element("desktopResult").label.contains("接管"))
        prepare()
        tap("desktopStop")
        wait("desktopResult","已停止本次操作")
        XCTAssertTrue(element("desktopResult").label.contains("已核实退出"))
        prepare()
        XCUIDevice.shared.press(.home)
        app.activate()
        wait("desktopResult","已核实退出")
        XCTAssertTrue(element("desktopResult").label.contains("连接中断"))
        XCTAssertTrue(app.buttons["重新开始观看"].exists)
    }
}
#endif
