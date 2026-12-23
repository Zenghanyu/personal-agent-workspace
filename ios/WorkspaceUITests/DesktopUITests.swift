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

    func testTerminalLineDraft() throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Workspace Terminal QA" else {
            throw XCTSkip("Use the dedicated terminal test node and simulator")
        }
        continueAfterFailure = false
        app.launch()
        let bar = app.tabBars.firstMatch
        XCTAssertTrue(bar.waitForExistence(timeout: 10))
        bar.buttons["工作台"].tap()
        let entry = element("workspaceTerminal")
        XCTAssertTrue(entry.waitForExistence(timeout: 8))
        entry.tap()
        let session = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'openShell-' AND label CONTAINS 'Line QA'")).firstMatch
        XCTAssertTrue(session.waitForExistence(timeout: 10))
        session.tap()
        wait("terminalConnection", "已连接")
        tap("terminalLineEditor")
        let draft = app.textViews["terminalLineText"].firstMatch
        XCTAssertTrue(draft.waitForExistence(timeout: 5))
        // A fresh simulator can show the QuickPath tutorial over the keyboard.
        let hint = app.buttons["Continue"].firstMatch
        if hint.exists && hint.isHittable { hint.tap() }
        func waitForRotation(_ control: XCUIElement) {
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isHittable == YES"), object: control)
            XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 5), .completed)
        }
        draft.tap()
        draft.typeText("one\ntwo")
        wait("terminalDraftStatus", "每次只能")
        XCTAssertFalse(app.buttons["terminalLineInsert"].isEnabled)
        XCTAssertFalse(app.buttons["terminalLineEnter"].isEnabled)
        tap("清空")
        let first = "printf 'UI_%s\\n'"
        draft.tap()
        draft.typeText(first)
        let phone = XCUIDevice.shared
        defer { phone.orientation = .portrait }
        phone.orientation = .landscapeLeft
        XCTAssertTrue(app.frame.width > app.frame.height)
        XCTAssertEqual(draft.value as? String, first)
        XCTAssertLessThan(element("terminalConnection").frame.maxX, draft.frame.minX)
        let submit = app.buttons["terminalLineEnter"]
        waitForRotation(submit)
        let keyboard = app.keyboards.firstMatch
        if keyboard.exists { XCTAssertLessThanOrEqual(submit.frame.maxY, keyboard.frame.minY + 1) }
        let landscape = XCTAttachment(screenshot: app.screenshot())
        landscape.name = "Terminal in landscape"
        landscape.lifetime = .keepAlways
        add(landscape)
        phone.orientation = .portrait
        XCTAssertEqual(draft.value as? String, first)
        if hint.exists && hint.isHittable { hint.tap() }
        waitForRotation(app.buttons["terminalLineClose"])
        tap("terminalLineClose")
        tap("terminalLineEditor")
        XCTAssertEqual(draft.value as? String, first)
        XCUIDevice.shared.press(.home)
        app.activate()
        wait("terminalConnection", "已连接")
        XCTAssertEqual(draft.value as? String, first)
        tap("terminalLineInsert")
        wait("terminalDraftStatus", "已发出")
        XCTAssertFalse(app.buttons["terminalLineEnter"].isEnabled)
        draft.tap()
        draft.typeText(" OK")
        tap("terminalLineEnter")
        wait("terminalDraftStatus", "已发出")
        XCTAssertFalse(app.buttons["terminalLineInsert"].isEnabled)
        wait("terminalConnection", "终端授权已撤回")
        XCTAssertTrue(element("terminalAccessRevoked").waitForExistence(timeout: 3))
        XCTAssertFalse(element("terminalSurface").exists)
        XCTAssertFalse(draft.exists)
        XCTAssertFalse(app.buttons["terminalLineEditor"].isEnabled)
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
