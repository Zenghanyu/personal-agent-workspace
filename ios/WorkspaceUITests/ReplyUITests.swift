import XCTest

#if targetEnvironment(simulator)
final class ReplyUITests: XCTestCase {
    @MainActor
    private func simulator() throws -> XCUIApplication {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Workspace Reply QA" else {
            throw XCTSkip("Use a dedicated simulator and disposable chat fixture")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        return app
    }

    @MainActor
    func testNamePersistsAndCanBeReset() throws {
        let app = try simulator()
        let title = app.buttons["renameAssistant"]
        XCTAssertTrue(title.waitForExistence(timeout: 8))
        title.tap()
        let input = app.textFields["assistantName"]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        input.tap()
        if let name = input.value as? String {
            input.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: name.count))
        }
        input.typeText("Orbit")
        app.buttons["saveAssistantName"].tap()
        XCTAssertTrue(app.navigationBars["Orbit"].waitForExistence(timeout: 6))
        app.terminate()
        app.launch()
        XCTAssertTrue(app.navigationBars["Orbit"].waitForExistence(timeout: 8))
        title.tap()
        app.buttons["恢复默认名字 Link"].tap()
        XCTAssertTrue(app.navigationBars["Link"].waitForExistence(timeout: 5))
    }

    @MainActor
    private func openReplyExport() throws -> XCUIApplication {
        let app = try simulator()
        let tabs = app.tabBars.firstMatch
        XCTAssertTrue(tabs.waitForExistence(timeout: 8))
        tabs.buttons["设备"].tap()
        guard app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Workspace Reply Files QA"))
            .firstMatch.waitForExistence(timeout: 4) else { throw XCTSkip("Requires --export recipients") }
        tabs.buttons["助手"].tap()
        app.buttons["新对话"].tap()
        let field = app.descendants(matching: .any).matching(identifier: "prompt").firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("Export")
        app.buttons["发送"].tap()
        let export = app.buttons["exportReply"].firstMatch
        XCTAssertTrue(export.waitForExistence(timeout: 12))
        if !export.isHittable { app.swipeUp() }
        export.tap()
        XCTAssertTrue(app.buttons["saveReply"].waitForExistence(timeout: 6))
        let preview = app.staticTexts["exportAnswerPreview"].firstMatch
        XCTAssertTrue(preview.label.contains("导出自查纪要"))
        XCTAssertFalse(preview.label.contains("private-stub"))
        return app
    }

    @MainActor
    func testSaveReplyToSimulatorFiles() throws {
        let app = try openReplyExport()
        app.buttons["Markdown"].firstMatch.tap()
        app.buttons["saveReply"].firstMatch.tap()
        let local = app.descendants(matching: .any).matching(NSPredicate(format: "label IN %@",
            ["On My iPhone", "我的 iPhone", "在我的 iPhone 上"])).firstMatch
        XCTAssertTrue(local.waitForExistence(timeout: 10))
        let save = app.buttons.matching(NSPredicate(format: "label IN %@", ["Save", "存储", "储存", "保存"])).firstMatch
        XCTAssertTrue(save.waitForExistence(timeout: 5))
        save.tap()
        XCTAssertTrue(app.staticTexts["已存储到「文件」。"].waitForExistence(timeout: 10))
    }

    @MainActor
    func testExportOneReplyToFileOnlyDevice() throws {
        let app = try openReplyExport()
        app.buttons["inspectExport"].firstMatch.tap()
        let full = app.staticTexts["fullExportText"].firstMatch
        XCTAssertTrue(full.waitForExistence(timeout: 5))
        XCTAssertTrue(full.label.hasSuffix("最后一行保留。"))
        XCTAssertFalse(full.label.contains("private-stub"))
        app.navigationBars["答复原文"].buttons.firstMatch.tap()
        app.buttons["Markdown"].firstMatch.tap()
        let targets = app.buttons.matching(identifier: "forwardReply")
        XCTAssertEqual(targets.count, 1)
        targets.firstMatch.tap()
        let file = app.textFields["文件名"].firstMatch
        XCTAssertTrue(file.waitForExistence(timeout: 5))
        XCTAssertTrue((file.value as? String)?.hasSuffix(".md") == true)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "有读取权限的配对均可见")).firstMatch.exists)
        app.buttons["确认发送"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["文件已送达并通过校验"].waitForExistence(timeout: 10))
        app.buttons["完成"].firstMatch.tap()
        app.buttons["关闭"].firstMatch.tap()
        XCTAssertEqual(app.buttons.matching(identifier: "exportReply").count, 1)
    }

    @MainActor
    func testReplySequence() throws {
        let app = try simulator()
        let tabs = app.tabBars.firstMatch
        XCTAssertTrue(tabs.waitForExistence(timeout: 8))
        tabs.buttons["设备"].tap()
        let marker = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Workspace Reply QA")).firstMatch
        guard marker.waitForExistence(timeout: 3) else { throw XCTSkip("Requires a disposable loopback gateway") }
        tabs.buttons["助手"].tap()
        app.buttons["新对话"].tap()
        let field = app.descendants(matching: .any).matching(identifier: "prompt").firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("Weekend")
        app.buttons["发送"].tap()
        let track = app.buttons["taskTimeline"].firstMatch
        XCTAssertTrue(track.waitForExistence(timeout: 6))
        XCTAssertTrue(app.staticTexts["处理思路"].waitForExistence(timeout: 6))
        let stop = app.buttons["取消任务"]
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label == %@", "取消任务")).count, 1)
        XCTAssertFalse(app.buttons["发送"].exists)
        XCTAssertTrue(app.buttons["voiceInput"].exists)
        XCTAssertFalse(app.buttons["voiceInput"].isEnabled)
        XCTAssertEqual(stop.frame.midY, field.frame.midY, accuracy: 4)
        let stopPosition = stop.frame
        screenshot("公开进度")
        let copy = app.buttons["copyReply"].firstMatch
        XCTAssertTrue(copy.waitForExistence(timeout: 12))
        let send = app.buttons["发送"]
        XCTAssertTrue(send.waitForExistence(timeout: 4))
        XCTAssertEqual(send.frame.midX, stopPosition.midX, accuracy: 1)
        XCTAssertEqual(send.frame.midY, stopPosition.midY, accuracy: 1)
        XCTAssertFalse(stop.exists)
        let answer = app.staticTexts["replyText"].firstMatch
        XCTAssertFalse(answer.label.contains("private-stub"))
        XCTAssertFalse(answer.label.contains("<outline>"))
        XCTAssertTrue(answer.label.contains("看日落"))
        let status = app.descendants(matching: .any).matching(identifier: "replyComplete").firstMatch
        let retry = app.buttons["regenerateReply"].firstMatch
        XCTAssertGreaterThanOrEqual(status.frame.minY, answer.frame.maxY)
        XCTAssertEqual(copy.frame.midY, status.frame.midY, accuracy: 2)
        XCTAssertEqual(retry.frame.midY, status.frame.midY, accuracy: 2)
        screenshot("回答和操作栏")
        copy.tap()
        XCTAssertEqual(copy.label, "已复制")
        track.tap()
        XCTAssertTrue(app.staticTexts["处理思路"].waitForExistence(timeout: 4))
        track.tap()
        field.tap()
        field.typeText("draft")
        XCTAssertEqual(track.value as? String, "已收起")
        // Tap the blank margin beside the timeline, inside the system's extended hit area.
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: 8, dy: track.frame.minY + 11)).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 4))
        XCTAssertEqual(track.value as? String, "已收起")
        XCTAssertTrue(retry.isHittable)
        retry.doubleTap()
        XCTAssertTrue(app.buttons["取消任务"].waitForExistence(timeout: 5))
        XCTAssertFalse(retry.isEnabled)
        XCTAssertTrue(app.buttons.matching(identifier: "copyReply").element(boundBy: 1).waitForExistence(timeout: 12))
        XCTAssertEqual(field.value as? String, "draft")
        XCTAssertEqual(app.buttons.matching(identifier: "copyReply").count, 2)
        screenshot("保留原回答和草稿")
        // Stop a third take while a new draft is present. This tap must never send the draft.
        app.buttons.matching(identifier: "regenerateReply").element(boundBy: 1).tap()
        XCTAssertTrue(stop.waitForExistence(timeout: 5))
        XCTAssertEqual(stop.frame.midX, stopPosition.midX, accuracy: 1)
        XCTAssertEqual(stop.frame.midY, stopPosition.midY, accuracy: 1)
        XCTAssertFalse(send.exists)
        XCTAssertFalse(app.buttons["voiceInput"].isEnabled)
        stop.tap()
        XCTAssertTrue(send.waitForExistence(timeout: 5))
        XCTAssertTrue(send.isEnabled)
        XCTAssertTrue(app.buttons["voiceInput"].isEnabled)
        XCTAssertEqual(field.value as? String, "draft")
        XCTAssertFalse(stop.exists)
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "已取消")).firstMatch.waitForExistence(timeout: 4))
        screenshot("停止后保留草稿")
        app.terminate()
        app.launchArguments = ["-workspace.assistantName", ""]
        app.launch()
        let intro = app.buttons["meetLink"]
        XCTAssertTrue(intro.waitForExistence(timeout: 8))
        intro.tap()
        XCTAssertTrue(app.staticTexts["firstGreeting"].waitForExistence(timeout: 4))
        app.buttons["关闭"].tap()
        XCTAssertTrue(copy.waitForExistence(timeout: 5))
    }

    @MainActor
    private func screenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
#endif
