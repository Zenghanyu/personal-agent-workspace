import XCTest

#if targetEnvironment(simulator)
final class DeviceCopyUITests: XCTestCase {
    @MainActor func testCacheThenRetrieveWithOriginOffline() throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Workspace Cache QA" else {
            throw XCTSkip("Dedicated loopback cache node pair required")
        }
        let app = XCUIApplication()
        continueAfterFailure = false
        let tabs = app.tabBars.firstMatch
        func hit(_ identifier: String, timeout: Double = 7) -> XCUIElement {
            let row=app.descendants(matching:.any).matching(identifier:identifier).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout:timeout),identifier)
            return row
        }
        func showOriginal() {
            XCTAssertTrue(tabs.waitForExistence(timeout:10))
            tabs.buttons["工作台"].tap()
            let files=app.descendants(matching:.any).matching(NSPredicate(format:"label BEGINSWITH %@", "成果文件")).firstMatch
            XCTAssertTrue(files.waitForExistence(timeout:10))
            files.tap()
            let name=app.buttons.matching(NSPredicate(format:"label CONTAINS %@", "Workspace-Relay.txt")).firstMatch
            XCTAssertTrue(name.waitForExistence(timeout:12))
            name.tap()
        }
        app.launch()
        showOriginal()
        hit("cacheToDevice").tap()
        let automatic = app.switches["cacheRecovery"].firstMatch
        XCTAssertTrue(automatic.waitForExistence(timeout: 7))
        XCTAssertEqual(automatic.value as? String, "0")
        automatic.coordinate(withNormalizedOffset: .init(dx: 0.92, dy: 0.5)).tap()
        XCTAssertEqual(automatic.value as? String, "1")
        hit("confirmCache").tap()
        _ = hit("cacheRecoveryUntil", timeout: 9)
        _ = hit("cacheComplete", timeout:30)
        XCTAssertFalse(app.staticTexts["文件已校验"].exists)
        app.buttons["关闭"].firstMatch.tap()
        _ = hit("openCachedFile")
        app.terminate()
        app.launch()
        showOriginal()
        hit("openCachedFile",timeout:10).tap()
        let download=app.buttons["下载到本机"].firstMatch
        XCTAssertTrue(download.waitForExistence(timeout:8))
        XCTAssertTrue(app.buttons["移除暂存副本"].exists)
        download.tap()
        XCTAssertTrue(app.staticTexts["文件已校验"].waitForExistence(timeout:15))
        XCTAssertTrue(app.buttons["预览"].exists)
        app.buttons["移除暂存副本"].tap()
        let confirm = app.buttons["确认移除"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 4))
        confirm.tap()
        XCTAssertTrue(app.buttons["移除暂存副本"].waitForNonExistence(timeout:7))
    }
}

#endif
