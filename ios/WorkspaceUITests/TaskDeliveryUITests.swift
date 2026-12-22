import XCTest

#if targetEnvironment(simulator)
final class TaskDeliveryUITests: XCTestCase {
    @MainActor func testReturnFromSimulatedBarkResult() throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Workspace Output QA" else {
            throw XCTSkip("Use the dedicated local result fixture")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        let bar = app.tabBars.firstMatch
        XCTAssertTrue(bar.waitForExistence(timeout: 10))
        bar.buttons["设备"].tap()
        let source = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Workspace Output QA")).firstMatch
        guard source.waitForExistence(timeout: 5) else { throw XCTSkip("Requires the isolated output node") }
        bar.buttons["助手"].tap()
        app.buttons["assistantNotifications"].tap()
        let link = app.descendants(matching: .any).matching(identifier: "barkSettings").firstMatch
        XCTAssertTrue(link.waitForExistence(timeout: 5))
        link.tap()
        let picker = app.descendants(matching: .any).matching(identifier: "barkResults").firstMatch
        guard picker.waitForExistence(timeout: 6) else { throw XCTSkip("Requires --result-simulator") }
        if !picker.isHittable { app.swipeUp() }
        picker.tap()
        app.buttons["仅成品和异常"].firstMatch.tap()
        let status = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "任务结果通知 · 仅成品和异常")).firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 8))
        app.terminate()
        app.launch()
        let new = app.buttons["新对话"]
        XCTAssertTrue(new.waitForExistence(timeout: 6))
        new.tap()
        let prompt = app.descendants(matching: .any).matching(identifier: "prompt").firstMatch
        prompt.tap()
        let request = "Continue OMP QA slow report"
        prompt.typeText(request)
        app.buttons["发送"].tap()
        XCTAssertTrue(app.buttons["取消任务"].waitForExistence(timeout: 5))
        XCUIDevice.shared.press(.home)
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let selector = NSPredicate(format: "label IN %@", ["Open", "打开"])
        let open = system.alerts.buttons.matching(selector).firstMatch
        if open.waitForExistence(timeout: 23) { open.tap() }
        let local = app.alerts.buttons.matching(selector).firstMatch
        if local.exists { local.tap() }
        XCTAssertTrue(app.buttons["查看完整对话"].waitForExistence(timeout: 12))
        XCTAssertTrue(app.staticTexts[request].exists)
        XCTAssertFalse(app.buttons["确认执行"].exists)
        let card = app.buttons["taskDelivery"].firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 8))
        card.tap()
        XCTAssertTrue(app.staticTexts["文件已校验"].waitForExistence(timeout: 8))
    }

    @MainActor private func launchReport(_ request: String) throws -> XCUIApplication {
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
        field.typeText(request)
        app.buttons["发送"].tap()
        return app
    }

    @MainActor func testInterruptedStatusAndHistoryReads() throws {
        let app = try launchReport("Continue OMP QA slow interrupted report")
        let field = app.descendants(matching: .any).matching(identifier: "prompt").firstMatch
        XCTAssertTrue(app.buttons["取消任务"].waitForExistence(timeout: 5))
        let reconnecting = app.descendants(matching: .any).matching(identifier: "conversationReconnecting").firstMatch
        XCTAssertTrue(reconnecting.waitForExistence(timeout: 6))
        field.tap()
        field.typeText("next draft")
        let card = app.buttons["taskDelivery"].firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 16))
        XCTAssertEqual(field.value as? String, "next draft")
        XCTAssertFalse(reconnecting.exists)
        XCTAssertFalse(app.buttons["取消任务"].exists)
        XCTAssertEqual(app.buttons.matching(identifier: "taskDelivery").count, 1)
        app.terminate()
        app.launch()
        XCTAssertTrue(card.waitForExistence(timeout: 13))
        XCTAssertFalse(reconnecting.exists)
        XCTAssertEqual(app.buttons.matching(identifier: "taskDelivery").count, 1)
        XCTAssertEqual(app.staticTexts["replyText"].firstMatch.label, "result")
    }

    @MainActor func testForegroundAfterInterruptedStatus() async throws {
        let app = try launchReport("Continue OMP QA slow interrupted report")
        let reconnecting = app.descendants(matching: .any).matching(identifier: "conversationReconnecting").firstMatch
        XCTAssertTrue(reconnecting.waitForExistence(timeout: 6))
        XCUIDevice.shared.press(.home)
        // The fixture takes eight seconds to finish. Keep the app in the background until then.
        try await Task.sleep(for: .seconds(9))
        XCTAssertTrue(app.state == .runningBackground || app.state == .runningBackgroundSuspended)
        app.activate()
        XCTAssertTrue(app.buttons["taskDelivery"].firstMatch.waitForExistence(timeout: 12))
        XCTAssertEqual(app.buttons.matching(identifier: "taskDelivery").count, 1)
        XCTAssertFalse(reconnecting.exists)
        XCTAssertFalse(app.buttons["取消任务"].exists)
        XCTAssertEqual(app.staticTexts["replyText"].firstMatch.label, "result")
    }

    @MainActor func testResumeAndOpenTaskOutput() throws {
        let app = try launchReport("Continue OMP QA stream report")
        let file = app.buttons["taskDelivery"].firstMatch
        let preview = app.staticTexts.matching(NSPredicate(format: "identifier == %@ AND label == %@",
                                                           "replyText", "正在生成报告")).firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 8))
        XCTAssertFalse(file.exists)
        XCTAssertFalse(app.staticTexts["private"].exists)
        XCTAssertTrue(app.buttons["取消任务"].exists)
        XCTAssertTrue(file.waitForExistence(timeout: 14))
        XCTAssertFalse(preview.exists)
        XCTAssertTrue(app.staticTexts["replyText"].firstMatch.label == "result")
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
