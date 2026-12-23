import XCTest

#if targetEnvironment(simulator)
final class NoticeUITests: XCTestCase {
    @MainActor
    func testReviewSourceAndOutcomeStayOnOnePairing() throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Workspace Review Task QA" else {
            throw XCTSkip("Use the disposable task review nodes")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        let banner = app.buttons["reviewBanner"]
        func waitForBanner(_ name: String) {
            let match = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "exists == YES AND label CONTAINS %@", name), object: banner)
            XCTAssertEqual(XCTWaiter.wait(for: [match], timeout: 12), .completed)
            XCTAssertTrue(banner.label.contains("Demo"))
            banner.tap()
        }
        waitForBanner("Review Studio")
        let prompt = app.staticTexts["reviewPrompt"]
        XCTAssertTrue(prompt.waitForExistence(timeout: 8))
        XCTAssertTrue(prompt.label.hasPrefix("Studio task"))
        let compactHeight = prompt.frame.height
        app.buttons["reviewInstruction"].tap()
        XCTAssertGreaterThan(prompt.frame.height, compactHeight)
        XCTAssertTrue(prompt.label.hasSuffix("EXACT_END"))
        XCTAssertFalse(app.staticTexts["Remote task"].exists)
        let approve = app.buttons["允许本次操作"]
        XCTAssertTrue(approve.isHittable)
        approve.tap()
        app.buttons["仅允许这一次"].firstMatch.tap()
        let receipt = app.staticTexts["电脑端已读取单次批准。执行结果请查看原任务。"]
        XCTAssertTrue(receipt.waitForExistence(timeout: 12))
        XCTAssertFalse(approve.exists)
        XCTAssertFalse(prompt.exists)
        app.buttons["reviewOutcome"].tap()
        let result = app.staticTexts["reviewTaskResult"]
        XCTAssertTrue(result.waitForExistence(timeout: 14))
        XCTAssertEqual(result.label, "Studio completed once")
        XCTAssertTrue(prompt.label.hasPrefix("Studio task"))
        app.buttons["reviewOutcome"].tap()
        XCTAssertFalse(result.exists)
        app.buttons["backToChat"].tap()
        waitForBanner("Review Remote")
        XCTAssertTrue(app.staticTexts["请求与原任务不一致，已停止处理。请在原设备核对任务。"]
            .waitForExistence(timeout: 8))
        XCTAssertFalse(approve.exists)
        XCTAssertFalse(app.buttons["拒绝"].exists)
        XCTAssertFalse(prompt.exists)
        XCTAssertFalse(result.exists)
        XCTAssertFalse(app.buttons["发送回答"].exists)
        app.buttons["重新核对"].tap()
        XCTAssertTrue(prompt.waitForExistence(timeout: 8))
        XCTAssertEqual(prompt.label, "Remote task")
        let send = app.buttons["发送回答"]
        XCTAssertFalse(send.isEnabled)
        app.buttons["PDF"].firstMatch.tap()
        send.tap()
        XCTAssertTrue(app.buttons["backToChat"].waitForNonExistence(timeout: 8))
        app.tabBars.firstMatch.buttons["动态"].tap()
        app.segmentedControls.buttons["待处理"].tap()
        let remote = app.buttons.matching(NSPredicate(
            format: "identifier == 'reviewHistory' AND label CONTAINS 'Review Remote'"
        )).firstMatch
        XCTAssertTrue(remote.waitForExistence(timeout: 12))
        remote.tap()
        XCTAssertTrue(app.staticTexts["电脑端已读取回答。"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.staticTexts["选择文件格式"].exists)
        XCTAssertFalse(prompt.exists)
        app.buttons["reviewOutcome"].tap()
        XCTAssertTrue(prompt.waitForExistence(timeout: 8))
        XCTAssertEqual(prompt.label, "Remote task")
        XCTAssertTrue(app.staticTexts["响应超时，请核对远端状态后重试。"].waitForExistence(timeout: 4))
        XCTAssertFalse(result.exists)
        XCTAssertFalse(approve.exists)
        XCTAssertFalse(send.exists)
    }

    @MainActor
    func testLeavingForegroundAndRemovingOnlyOnePoller() async throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Workspace Poll QA" else {
            throw XCTSkip("Requires the disposable foreground lease fixture")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        let banner = app.buttons["reviewBanner"]
        XCTAssertTrue(banner.waitForExistence(timeout: 10))
        XCTAssertTrue(banner.label.contains("Poll Slow QA"))
        banner.tap()
        XCTAssertTrue(app.staticTexts["切到后台后交回电脑"].waitForExistence(timeout: 5))
        XCUIDevice.shared.press(.home)
        // The test node has no background delivery. Allow its 15-second presence lease to expire.
        try await Task.sleep(for: .seconds(18))
        app.activate()
        XCTAssertTrue(app.staticTexts["请求已取消，不能再提交。"].waitForExistence(timeout: 6))
        XCTAssertFalse(app.buttons["允许本次操作"].exists)
        app.buttons["backToChat"].tap()
        XCTAssertTrue(banner.waitForExistence(timeout: 9))
        banner.tap()
        XCTAssertTrue(app.staticTexts["解除模拟配对时关闭请求"].waitForExistence(timeout: 5))
        app.buttons["backToChat"].tap()
        let bar = app.tabBars.firstMatch
        bar.buttons["设备"].tap()
        let primary = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Poll Slow QA")).firstMatch
        XCTAssertTrue(primary.waitForExistence(timeout: 4))
        primary.tap()
        guard app.staticTexts["连接地址, 127.0.0.1:17477"].waitForExistence(timeout: 5) else {
            return XCTFail("Expected a disposable loopback node")
        }
        let remove = app.buttons["解除配对"]
        if !remove.exists || !remove.isHittable { app.swipeUp() }
        remove.tap()
        app.buttons["撤销权限并移除"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["设备"].waitForExistence(timeout: 6))
        XCTAssertFalse(primary.exists)
        bar.buttons["助手"].tap()
        XCTAssertTrue(banner.waitForExistence(timeout: 9))
        XCTAssertTrue(banner.label.contains("Poll Fast QA"))
        banner.tap()
        XCTAssertTrue(app.staticTexts["保留的副设备"].waitForExistence(timeout: 5))
        app.buttons["拒绝"].tap()
        XCTAssertTrue(app.buttons["backToChat"].waitForNonExistence(timeout: 5))
    }

    @MainActor
    func testReconnectOriginalPrimaryAfterHandlingAnotherRequest() throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Workspace Poll QA" else {
            throw XCTSkip("Requires the disposable primary restart fixture")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        let bar = app.tabBars.firstMatch
        XCTAssertTrue(bar.waitForExistence(timeout: 8))
        let banner = app.buttons["reviewBanner"]
        let retry = app.buttons["retryDeviceConnection"]
        bar.buttons["工作台"].tap()
        XCTAssertTrue(retry.waitForExistence(timeout: 6))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "原服务")).firstMatch.exists)
        bar.buttons["设备"].tap()
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Poll Slow QA")).firstMatch.tap()
        let inspect = app.buttons["inspectPairing"]
        XCTAssertTrue(inspect.waitForExistence(timeout: 5))
        inspect.tap()
        let fingerprint = app.staticTexts["pairedFingerprint"]
        XCTAssertTrue(fingerprint.waitForExistence(timeout: 5))
        let saved = fingerprint.label
        XCTAssertNotNil(saved.range(of: #"^[a-f0-9]{12}…[a-f0-9]{12}$"#, options: .regularExpression))
        let suffix = app.descendants(matching: .any).matching(identifier: "pairedPhoneSuffix").firstMatch
        XCTAssertNotNil(suffix.label.range(of: #"[a-f0-9]{6}$"#, options: .regularExpression))
        app.buttons["关闭"].tap()
        XCTAssertTrue(retry.waitForExistence(timeout: 4))
        bar.buttons["助手"].tap()
        XCTAssertTrue(banner.waitForExistence(timeout: 10))
        XCTAssertTrue(banner.label.contains("Poll Fast QA"))
        banner.tap()
        XCTAssertTrue(app.staticTexts["副设备可以继续工作"].waitForExistence(timeout: 5))
        app.buttons["拒绝"].tap()
        XCTAssertTrue(app.buttons["backToChat"].waitForNonExistence(timeout: 4))
        bar.buttons["工作台"].tap()
        // A scheduled refresh may have already reconnected on slower simulators.
        if retry.exists { retry.tap() }
        XCTAssertTrue(retry.waitForNonExistence(timeout: 6))
        bar.buttons["设备"].tap()
        inspect.tap()
        XCTAssertTrue(fingerprint.waitForExistence(timeout: 4))
        XCTAssertEqual(fingerprint.label, saved)
        app.buttons["关闭"].tap()
        bar.buttons["助手"].tap()
        XCTAssertTrue(banner.waitForExistence(timeout: 9))
        XCTAssertTrue(banner.label.contains("Poll Slow QA"))
        banner.tap()
        XCTAssertTrue(app.staticTexts["主设备重新上线"].waitForExistence(timeout: 5))
        app.buttons["拒绝"].tap()
        XCTAssertTrue(app.buttons["backToChat"].waitForNonExistence(timeout: 5))
    }

    @MainActor
    func testSlowDeviceDoesNotDelayOtherApprovals() throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Workspace Poll QA" else {
            throw XCTSkip("Requires two disposable review nodes")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        let banner = app.buttons["reviewBanner"]
        for (index, title) in ["第一条模拟请求", "第二条模拟请求"].enumerated() {
            XCTAssertTrue(banner.waitForExistence(timeout: index == 0 ? 12 : 23))
            XCTAssertTrue(banner.label.contains("Poll Fast QA") && banner.label.contains("Workspace"))
            banner.tap()
            XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 4))
            app.buttons["拒绝"].tap()
            XCTAssertTrue(app.buttons["backToChat"].waitForNonExistence(timeout: 5))
        }
        XCTAssertFalse(banner.exists)
    }

    @MainActor
    func testRecoverLostAnswerAndApprovalReceipts() throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Workspace Alerts QA" else {
            throw XCTSkip("Requires the disposable review recovery service")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        let banner = app.buttons["reviewBanner"]
        guard banner.waitForExistence(timeout: 12), banner.label.contains("Workspace Alert QA") else {
            throw XCTSkip("Dedicated alert fixture not connected")
        }
        banner.tap()
        let recheck = app.buttons["recheckReview"]
        XCTAssertTrue(recheck.waitForExistence(timeout: 12))
        XCTAssertFalse(app.buttons["发送回答"].exists)
        XCTAssertFalse(app.buttons["拒绝"].exists)
        recheck.tap()
        XCTAssertTrue(app.staticTexts["核对回答送达"].waitForExistence(timeout: 6))
        let field = app.descendants(matching: .any).matching(identifier: "reviewAnswer").firstMatch
        field.tap()
        field.typeText("Swift")
        app.buttons["发送回答"].tap()
        let retry = app.staticTexts["设备尚未记录决定，请重新核对后提交。"]
        XCTAssertTrue(retry.waitForExistence(timeout: 12))
        XCTAssertEqual(field.value as? String, "Swift")
        XCTAssertTrue(app.buttons["发送回答"].isEnabled)
        app.buttons["发送回答"].tap()
        let saved = app.staticTexts["设备已保存决定，等待电脑端读取。"]
        XCTAssertTrue(saved.waitForExistence(timeout: 6))
        XCTAssertFalse(app.buttons["发送回答"].exists)
        XCTAssertFalse(field.exists)
        XCTAssertTrue(app.staticTexts["电脑端已读取回答。"].waitForExistence(timeout: 12))
        XCTAssertFalse(app.staticTexts["合成格式"].exists)
        app.buttons["backToChat"].tap()
        XCTAssertTrue(banner.waitForExistence(timeout: 12))
        banner.tap()
        XCTAssertTrue(app.staticTexts["核对批准送达"].waitForExistence(timeout: 8))
        app.buttons["允许本次操作"].tap()
        app.buttons["仅允许这一次"].firstMatch.tap()
        XCTAssertTrue(saved.waitForExistence(timeout: 6))
        XCTAssertFalse(app.buttons["允许本次操作"].exists)
        XCTAssertFalse(app.buttons["拒绝"].exists)
        XCTAssertTrue(app.staticTexts["电脑端已读取单次批准。执行结果请查看原任务。"].waitForExistence(timeout: 12))
        XCTAssertFalse(app.staticTexts["Simulated only"].exists)
        app.buttons["backToChat"].tap()
        app.tabBars.firstMatch.buttons["动态"].tap()
        app.segmentedControls.buttons["待处理"].tap()
        let history = app.buttons.matching(identifier: "reviewHistory").firstMatch
        XCTAssertTrue(history.waitForExistence(timeout: 8))
        history.tap()
        XCTAssertTrue(app.staticTexts["电脑端已读取单次批准。执行结果请查看原任务。"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["允许本次操作"].exists)
        XCTAssertFalse(app.buttons["拒绝"].exists)
    }

    @MainActor
    func testNotificationPreferences() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        let bell = app.buttons["assistantNotifications"]
        XCTAssertTrue(bell.waitForExistence(timeout: 8))
        bell.tap()
        XCTAssertTrue(app.navigationBars["通知"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.switches["enableNotices"].exists || app.buttons["在 iPhone 设置中允许通知"].exists)
        app.navigationBars["通知"].buttons["关闭"].tap()
        XCTAssertTrue(app.buttons["renameAssistant"].waitForExistence(timeout: 3))
    }

    @MainActor
    func testIsolatedNotificationRoundTrip() throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Workspace Alerts QA" else {
            throw XCTSkip("Only run this test on the dedicated Workspace Alerts QA simulator")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        let bar = app.tabBars.firstMatch
        XCTAssertTrue(bar.waitForExistence(timeout: 10))
        bar.buttons["设备"].tap()
        let marker = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Workspace Alert QA")).firstMatch
        guard marker.waitForExistence(timeout: 3) else { throw XCTSkip("Requires the disposable loopback alert fixture") }
        bar.buttons["助手"].tap()
        app.buttons["assistantNotifications"].tap()
        let preferences = app.navigationBars["通知"]
        XCTAssertTrue(preferences.waitForExistence(timeout: 4))
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let alerts = app.switches["enableNotices"].firstMatch
        XCTAssertTrue(alerts.exists)
        if alerts.value as? String != "1" {
            alerts.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
            let allow = system.buttons.matching(NSPredicate(format: "label IN %@", ["Allow", "允许"])).firstMatch
            if allow.waitForExistence(timeout: 4) { allow.tap() }
        }
        preferences.buttons["关闭"].tap()
        let field = app.descendants(matching: .any).matching(identifier: "prompt").firstMatch
        field.tap()
        field.typeText("draft")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.23)).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 4))
        bar.buttons["动态"].tap()
        let question = system.staticTexts["助手有问题想问你"].firstMatch
        XCTAssertTrue(question.waitForExistence(timeout: 35))
        question.tap()
        XCTAssertTrue(app.staticTexts["测试问题"].waitForExistence(timeout: 10))
        XCTAssertTrue(bar.buttons["助手"].isSelected)
        let answer = app.descendants(matching: .any).matching(identifier: "reviewAnswer").firstMatch
        answer.tap()
        answer.typeText("Swift")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.23)).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 4))
        app.buttons["发送回答"].tap()
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertEqual(field.value as? String, "draft")
        let banner = app.buttons["reviewBanner"]
        XCTAssertTrue(banner.waitForExistence(timeout: 20))
        banner.tap()
        XCTAssertTrue(app.staticTexts["git status"].waitForExistence(timeout: 6))
        app.buttons["允许本次操作"].tap()
        app.buttons["仅允许这一次"].firstMatch.tap()
        XCTAssertTrue(field.waitForExistence(timeout: 6))
        XCUIDevice.shared.press(.home)
        let remote = system.staticTexts["Workspace 模拟远程提醒"].firstMatch
        XCTAssertTrue(remote.waitForExistence(timeout: 30))
        remote.tap()
        XCTAssertTrue(app.staticTexts["只读核对"].waitForExistence(timeout: 10))
        XCTAssertTrue(bar.buttons["助手"].isSelected)
        app.buttons["拒绝"].tap()
        XCTAssertTrue(field.waitForExistence(timeout: 6))
        XCTAssertEqual(field.value as? String, "draft")
    }
}
#endif
