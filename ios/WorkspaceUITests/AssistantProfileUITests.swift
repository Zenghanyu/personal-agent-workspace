import XCTest

#if targetEnvironment(simulator)
final class AssistantProfileUITests: XCTestCase {
    @MainActor func testSaveRestartReadUsageThenClear() throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Workspace Tools QA" else {
            throw XCTSkip("Use a dedicated synthetic assistant")
        }
        let app = XCUIApplication()
        continueAfterFailure = false
        app.launch()
        func tap(_ id: String) {
            let element = app.buttons[id].firstMatch
            XCTAssertTrue(element.waitForExistence(timeout:8),id)
            element.tap()
        }
        func settings(_ target: String) {
            tap("个人设置")
            tap(target)
        }
        func save() {
            tap("savePreferences")
            tap("确认保存")
            let saved = app.descendants(matching:.any).matching(identifier:"memorySaved").firstMatch
            XCTAssertTrue(saved.waitForExistence(timeout:6))
        }
        func testReply(_ prompt: String, reply: String) {
            tap("新对话")
            let field = app.descendants(matching:.any).matching(identifier:"prompt").firstMatch
            XCTAssertTrue(field.waitForExistence(timeout:7))
            field.tap()
            field.typeText(prompt)
            tap("发送")
            XCTAssertTrue(app.staticTexts.matching(NSPredicate(format:"label == %@",reply)).firstMatch.waitForExistence(timeout:10))
        }
        settings("assistantSettings")
        tap("chatModel")
        tap("DeepSeek V4 Pro")
        let enabled = app.switches["enableMemory"].firstMatch
        XCTAssertTrue(enabled.waitForExistence(timeout:5))
        if enabled.value as? String != "1" { enabled.coordinate(withNormalizedOffset:.init(dx:0.92,dy:0.5)).tap() }
        let editor = app.textViews["memoryNotes"].firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout:5))
        if editor.value as? String != "short replies" {
            editor.tap()
            editor.typeText("short replies")
        }
        save()
        app.terminate()
        app.launch()
        testReply("Check saved preferences",reply:"模型和偏好已核对。")
        settings("assistantUsage")
        XCTAssertTrue(app.staticTexts["其中缓存命中"].waitForExistence(timeout:6))
        XCTAssertTrue(app.staticTexts["预估费用 · 美元"].exists)
        app.navigationBars.buttons.firstMatch.tap()
        tap("assistantSettings")
        XCTAssertTrue(editor.waitForExistence(timeout:6))
        XCTAssertEqual(editor.value as? String,"short replies")
        tap("清空笔记")
        tap("chatModel")
        tap("跟随主机")
        save()
        app.terminate()
        app.launch()
        testReply("Check cleared preferences",reply:"笔记已移除。")
    }
}
#endif
