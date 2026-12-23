import XCTest

#if targetEnvironment(simulator)
final class DeliveryUITests: XCTestCase {
    @MainActor
    func testPendingUploads() throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Workspace Upload QA" else {
            throw XCTSkip("Use the dedicated upload simulator")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        func label(_ text: String) -> XCUIElement {
            app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
        }
        func tap(_ element: XCUIElement) {
            XCTAssertTrue(element.waitForExistence(timeout: 10))
            element.tap()
        }
        app.launch()
        tap(app.tabBars.firstMatch.buttons["工作台"])
        tap(label("成果文件"))
        tap(app.buttons["pendingUploads"])
        XCTAssertTrue(label("discard.txt").waitForExistence(timeout: 10))
        XCTAssertTrue(label("剩余 17 字节").exists)
        XCTAssertTrue(app.buttons["选择原文件续传"].exists)
        let discard = app.buttons["放弃上传 discard.txt"]
        tap(discard)
        tap(app.alerts.buttons["取消"])
        XCTAssertTrue(app.alerts.firstMatch.waitForNonExistence(timeout: 4))
        tap(discard)
        tap(app.alerts.buttons["确认放弃"])
        XCTAssertTrue(app.alerts.firstMatch.waitForNonExistence(timeout: 4))
        // The fixture replaces this upload before processing the first delete.
        XCTAssertTrue(label("上传进度已变化").waitForExistence(timeout: 8))
        tap(discard)
        tap(app.alerts.buttons["确认放弃"])
        XCTAssertTrue(discard.waitForNonExistence(timeout: 8))
        XCTAssertTrue(label("publish.txt").waitForExistence(timeout: 8))
        tap(app.buttons["校验并交付"])
        tap(app.alerts.buttons["确认交付"])
        XCTAssertTrue(label("没有未完成的上传").waitForExistence(timeout: 8))
        app.navigationBars["未完成的上传"].buttons.firstMatch.tap()
        let delivered = label("publish.txt")
        tap(delivered)
        XCTAssertTrue(app.staticTexts["文件已校验"].waitForExistence(timeout: 10))
    }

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
