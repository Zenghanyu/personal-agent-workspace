import XCTest

#if targetEnvironment(simulator)
final class DeliveryUITests: XCTestCase {
    @MainActor
    func testNewFileNoticeSaveAndOfflinePreview() throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Workspace Files QA" else {
            throw XCTSkip("Only run on the dedicated file simulator")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let bar = app.tabBars.firstMatch
        func files() {
            XCTAssertTrue(bar.waitForExistence(timeout: 12))
            bar.buttons["工作台"].tap()
            let row = app.descendants(matching: .any)
                .matching(NSPredicate(format: "label BEGINSWITH %@", "成果文件")).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 10))
            row.tap()
        }
        func activate(_ name: String) {
            let toggle = app.switches[name].firstMatch
            XCTAssertTrue(toggle.waitForExistence(timeout: 4))
            if toggle.value as? String != "1" {
                toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
            }
        }
        func allow(_ labels: [String]) {
            let predicate = NSPredicate(format: "label IN %@", labels)
            let native = system.alerts.buttons.matching(predicate).firstMatch
            if native.waitForExistence(timeout: 3) { native.tap(); return }
            let hosted = app.alerts.buttons.matching(predicate).firstMatch
            if hosted.exists { hosted.tap() }
        }
        app.launch()
        XCTAssertTrue(bar.waitForExistence(timeout: 10))
        bar.buttons["设备"].tap()
        let fixture = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Workspace Files QA")).firstMatch
        XCTAssertTrue(fixture.waitForExistence(timeout: 6))
        bar.buttons["助手"].tap()
        app.buttons["assistantNotifications"].tap()
        activate("enableNotices")
        allow(["Allow", "允许"])
        activate("notifyFiles")
        app.navigationBars["通知"].buttons["关闭"].tap()
        files()
        let seed = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Workspace-Start.txt")).firstMatch
        XCTAssertTrue(seed.waitForExistence(timeout: 10))
        seed.tap()
        XCTAssertTrue(app.staticTexts["文件已校验"].waitForExistence(timeout: 7))
        bar.buttons["动态"].tap()
        let banner = system.staticTexts["有一份新成果"].firstMatch
        XCTAssertTrue(banner.waitForExistence(timeout: 50))
        XCTAssertFalse(system.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Workspace-Preview-")).firstMatch.exists)
        banner.tap()
        let save = app.buttons["saveDeliveryPhoto"]
        XCTAssertTrue(save.waitForExistence(timeout: 10))
        save.tap()
        allow(["Allow", "允许", "Add Photos Only", "仅添加照片", "允许添加照片"])
        XCTAssertTrue(app.staticTexts["已存入相册"].waitForExistence(timeout: 8))
        app.terminate()
        app.launch()
        files()
        let cached = app.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@", "Workspace-Preview-")).firstMatch
        XCTAssertTrue(cached.waitForExistence(timeout: 7))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "显示上次同步")).firstMatch
            .waitForExistence(timeout: 10))
        cached.tap()
        XCTAssertTrue(app.staticTexts["文件已校验"].waitForExistence(timeout: 8))
        let preview = app.buttons["预览"]
        XCTAssertTrue(preview.waitForExistence(timeout: 5))
        preview.tap()
        // iOS may retain the presenting view in its accessibility tree while Quick Look is visible.
        XCTAssertTrue(app.otherElements["QLPreviewControllerView"].waitForExistence(timeout: 10))
    }
}
#endif
