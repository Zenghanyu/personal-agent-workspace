#if targetEnvironment(simulator)
import XCTest

final class VoiceInputUITests: XCTestCase {
    @MainActor private func launch(denied: Bool = false) throws -> XCUIApplication {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Workspace Voice QA" else {
            throw XCTSkip("Use an isolated Workspace Voice QA simulator")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        let device: [String: Any] = [
            "id": "voice", "name": "Mac QA", "role": "primary", "platform": "Darwin",
            "client": "speech", "grants": ["sessions"], "tags": [], "group": "",
            "address": ["endpoint": "https://127.0.0.1:17443", "pin": String(repeating: "c", count: 64)]
        ]
        let data = try JSONSerialization.data(withJSONObject: [device])
        app.launchArguments = ["-workspace.pairedDevices.v1", "<" + data.map { String(format: "%02x", $0) }.joined() + ">"]
        app.launchEnvironment["PAW_VOICE_FIXTURE"] = denied ? "denied" : "words"
        app.launch()
        XCTAssertTrue(app.buttons["voiceInput"].waitForExistence(timeout: 8))
        return app
    }

    @MainActor private func capture(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor private func begin(_ app: XCUIApplication, button: String = "voiceInput") {
        app.buttons[button].tap()
        let start = app.buttons["startVoice"]
        XCTAssertTrue(start.waitForExistence(timeout: 4))
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        start.tap()
    }

    @MainActor func testVoiceIsDraftOnlyAndCancellationPreservesTyping() throws {
        let app = try launch()
        let field = app.descendants(matching: .any).matching(identifier: "prompt").firstMatch
        field.tap()
        field.typeText("draft")
        let origin = app.buttons["发送"].frame
        begin(app)
        let stop = app.buttons["stopVoice"]
        XCTAssertTrue(stop.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["insertVoice"].exists)
        app.buttons["cancelVoice"].tap()
        XCTAssertTrue(stop.waitForNonExistence(timeout: 4))
        XCTAssertEqual(field.value as? String, "draft")
        begin(app)
        stop.tap()
        let insert = app.buttons["insertVoice"]
        XCTAssertTrue(insert.waitForExistence(timeout: 4))
        XCTAssertTrue(app.staticTexts["测试语音草稿"].exists || app.staticTexts["voiceTranscript"].exists)
        capture("核对语音")
        app.buttons["retryVoice"].tap()
        XCTAssertTrue(stop.waitForExistence(timeout: 3))
        stop.tap()
        insert.tap()
        XCTAssertTrue(insert.waitForNonExistence(timeout: 4))
        XCTAssertEqual(field.value as? String, "draft\n测试语音草稿")
        XCTAssertEqual(app.buttons["发送"].frame.midX, origin.midX, accuracy: 1)
        XCTAssertFalse(app.buttons["取消任务"].exists)
        capture("语音加入草稿")
    }

    @MainActor func testDeniedPermissionKeepsDraftAndAllowsTyping() throws {
        let app = try launch(denied: true)
        let field = app.descendants(matching: .any).matching(identifier: "prompt").firstMatch
        field.tap()
        field.typeText("keep")
        begin(app)
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "voiceIssue").firstMatch.waitForExistence(timeout: 4))
        XCTAssertFalse(app.buttons["stopVoice"].exists)
        XCTAssertFalse(app.buttons["insertVoice"].exists)
        app.buttons["cancelVoice"].tap()
        XCTAssertTrue(app.buttons["cancelVoice"].waitForNonExistence(timeout: 4))
        XCTAssertEqual(field.value as? String, "keep")
        field.tap()
        field.typeText("a")
        XCTAssertEqual((field.value as? String)?.replacingOccurrences(of: "a", with: ""), "keep")
    }

    @MainActor func testDirectChatDoesNotSendAfterTranscription() throws {
        let app = try launch()
        app.navigationBars.firstMatch.buttons["个人设置"].tap()
        app.buttons["直连 OpenClaw 网关"].tap()
        let field = app.descendants(matching: .any).matching(identifier: "directPrompt").firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        begin(app, button: "directVoiceInput")
        app.buttons["stopVoice"].tap()
        let insert = app.buttons["insertVoice"]
        insert.tap()
        XCTAssertTrue(insert.waitForNonExistence(timeout: 4))
        XCTAssertEqual(field.value as? String, "测试语音草稿")
        XCTAssertFalse(app.buttons["取消任务"].exists)
    }

    @MainActor func testBackgroundDropsSpeechButKeepsOriginalDraft() throws {
        let app = try launch()
        let field = app.descendants(matching: .any).matching(identifier: "prompt").firstMatch
        field.tap()
        field.typeText("original")
        begin(app)
        XCTAssertTrue(app.buttons["stopVoice"].waitForExistence(timeout: 4))
        capture("录音面板")
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 5))
        app.activate()
        XCTAssertTrue(app.buttons["voiceInput"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["stopVoice"].exists)
        XCTAssertFalse(app.buttons["insertVoice"].exists)
        XCTAssertFalse(app.staticTexts["voiceTranscript"].exists)
        XCTAssertEqual(field.value as? String, "original")
    }
}
#endif
