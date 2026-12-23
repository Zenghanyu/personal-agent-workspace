import XCTest

#if targetEnvironment(simulator)
final class TaskDeliveryUITests: XCTestCase {
    @MainActor func testOpenProjectOnlyOnSelectedComputer() throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Workspace Routing QA" else {
            throw XCTSkip("Only run with the disposable routing fixture")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        let tab = app.tabBars.buttons["设备"].firstMatch
        XCTAssertTrue(tab.waitForExistence(timeout: 10))
        tab.tap()
        let studio = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Studio")).firstMatch
        XCTAssertTrue(studio.waitForExistence(timeout: 10))
        studio.tap()
        let project = app.buttons["projectSessions-shared"].firstMatch
        XCTAssertTrue(project.waitForExistence(timeout: 10))
        if !project.isHittable { app.swipeUp() }
        XCTAssertTrue(project.label.contains("1 个会话"))
        project.tap()
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "openSession-"))
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 8))
        XCTAssertEqual(rows.count, 1)
        XCTAssertTrue(rows.firstMatch.label.contains("Studio"))
        XCTAssertFalse(rows.firstMatch.label.contains("Cloud"))
        rows.firstMatch.tap()
        XCTAssertTrue(app.buttons["Studio · shared · OMP"].waitForExistence(timeout: 7))
        let field = app.descendants(matching: .any).matching(identifier: "prompt").firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 6))
        let request = "Use local changes"
        field.tap()
        field.typeText(request)
        app.buttons["发送"].tap()
        let failure = app.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@", "电脑上的会话已经更新")
        ).firstMatch
        XCTAssertTrue(failure.waitForExistence(timeout: 10))
        XCTAssertEqual(field.value as? String, request)
        XCTAssertFalse(app.buttons["确认执行"].exists)
        app.buttons["发送"].tap()
        XCTAssertTrue(app.buttons["确认执行"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Studio · shared · OMP"].exists)
        app.buttons["取消任务"].tap()
        XCTAssertTrue(app.buttons["确认执行"].waitForNonExistence(timeout: 8))
    }

    @MainActor func testHandoffKeepsDraftWhenSessionChanges() throws {
        try checkHandoff(project: "shared", request: "Continue Studio OMP shared")
    }

    @MainActor func testHandoffWithDeviceAndToolInQuotedName() throws {
        try checkHandoff(project: "Cloud Codex CLI", request: #"Continue Studio OMP project "Cloud Codex CLI""#)
    }

    @MainActor func testAliasSeparatesSameNamedNodesAfterRelaunch() throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Workspace Alias QA" else {
            throw XCTSkip("Only run with the disposable same-name nodes")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        let devices = app.tabBars.firstMatch.buttons["设备"]
        XCTAssertTrue(devices.waitForExistence(timeout: 10))
        devices.tap()
        let names = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Compute · "))
        XCTAssertTrue(names.firstMatch.waitForExistence(timeout: 10))
        XCTAssertEqual(names.count, 2)
        let other = names.element(boundBy: 1).label
        XCTAssertNotEqual(names.firstMatch.label, other)
        names.firstMatch.tap()
        let edit = app.buttons["editDeviceAlias"]
        XCTAssertTrue(edit.waitForExistence(timeout: 6))
        edit.tap()
        let alias = app.textFields["deviceAliasInput"]
        XCTAssertTrue(alias.waitForExistence(timeout: 6))
        let hint = app.buttons["Continue"].firstMatch
        if hint.exists && hint.isHittable { hint.tap() }
        alias.tap()
        alias.typeText("Compute")
        let save = app.buttons["saveDeviceAlias"]
        XCTAssertFalse(save.isEnabled)
        app.buttons["恢复配对原名"].tap()
        alias.tap()
        alias.typeText("Studio")
        XCTAssertTrue(save.isEnabled)
        save.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["deviceTitle"].label, "Studio")
        app.buttons["inspectPairing"].tap()
        let lines = app.descendants(matching: .any)
        func hasRow(_ title: String, _ value: String) -> Bool {
            let row = lines.matching(NSPredicate(format: "label CONTAINS %@ AND label ENDSWITH %@", title, value)).firstMatch
            return row.waitForExistence(timeout: 5)
        }
        XCTAssertTrue(hasRow("配对原名", "Compute"))
        XCTAssertTrue(hasRow("本机别名", "Studio"))
        app.buttons["关闭"].tap()
        XCTAssertTrue(edit.waitForExistence(timeout: 5))
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(names.firstMatch.waitForExistence(timeout: 6))
        XCTAssertEqual(names.count, 1)
        XCTAssertEqual(names.firstMatch.label, other)
        app.terminate()
        app.launch()
        devices.tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Studio"))
            .firstMatch.waitForExistence(timeout: 6))
        XCTAssertEqual(names.count, 1)
        app.tabBars.firstMatch.buttons["助手"].tap()
        try handoff(app, project: "shared", request: #"Continue on "Studio" OMP shared"#)
    }

    @MainActor private func checkHandoff(project: String, request: String) throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == "Workspace Routing QA" else {
            throw XCTSkip("Only run with the disposable routing fixture")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        try handoff(app, project: project, request: request)
    }

    @MainActor private func handoff(_ app: XCUIApplication, project: String, request: String) throws {
        XCTAssertTrue(app.buttons["新对话"].waitForExistence(timeout: 10))
        app.buttons["新对话"].tap()
        XCTAssertTrue(app.buttons["executionMode"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["executionMode"].label.contains("辅助模式"))
        let field = app.descendants(matching: .any).matching(identifier: "prompt").firstMatch
        for (input, reason) in [("Continue project missing", "找不到指定的项目"), (request, "电脑上的会话已经更新")] {
            app.buttons["新对话"].tap()
            field.tap()
            field.typeText(input)
            app.buttons["发送"].tap()
            let failure = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", reason)).firstMatch
            XCTAssertTrue(failure.waitForExistence(timeout: 10))
            XCTAssertEqual(field.value as? String, input)
            XCTAssertFalse(app.buttons["确认执行"].exists)
        }
        app.buttons["发送"].tap()
        XCTAssertTrue(app.buttons["确认执行"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Studio · \(project) · OMP"].exists)
        app.buttons["取消任务"].tap()
        XCTAssertTrue(app.buttons["确认执行"].waitForNonExistence(timeout: 8))
    }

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

    @MainActor private func launchReport(_ request: String, ask: Bool = false) throws -> XCUIApplication {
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
        if ask {
            app.buttons["executionMode"].tap()
            app.buttons["仅下一条先确认"].firstMatch.tap()
        }
        let field = app.descendants(matching: .any).matching(identifier: "prompt").firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText(request)
        app.buttons["发送"].tap()
        return app
    }

    @MainActor private func waitForState(_ title: String, in app: XCUIApplication) {
        let status = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == %@ AND label CONTAINS %@", "requestJobState", title)
        ).firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 20))
        XCTAssertFalse(app.buttons["确认执行"].exists)
        XCTAssertFalse(app.buttons["拒绝"].exists)
        XCTAssertTrue(app.buttons["查看完整对话"].exists)
    }

    @MainActor func testRecoverApprovedTaskWithoutReplay() throws {
        let app = try launchReport("Continue OMP QA slow receipt approval", ask: true)
        let banner = app.buttons["reviewBanner"]
        XCTAssertTrue(banner.waitForExistence(timeout: 8))
        let field = app.descendants(matching: .any).matching(identifier: "prompt").firstMatch
        field.tap()
        field.typeText("next draft")
        banner.tap()
        XCTAssertTrue(app.buttons["拒绝"].waitForExistence(timeout: 8))
        app.buttons["确认执行"].tap()
        app.buttons["返回核对"].firstMatch.tap()
        XCTAssertTrue(app.buttons["拒绝"].exists)
        app.buttons["确认执行"].tap()
        app.buttons["确认执行一次"].firstMatch.tap()
        waitForState("已完成", in: app)
        XCTAssertTrue(app.staticTexts["result"].firstMatch.exists)
        app.buttons["backToChat"].tap()
        XCTAssertTrue(field.waitForExistence(timeout: 6))
        XCTAssertEqual(field.value as? String, "next draft")
        XCTAssertTrue(app.buttons["taskDelivery"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(banner.exists)
    }

    @MainActor func testRecoverMissingDeclineFromConversation() throws {
        let app = try launchReport("Continue OMP QA receipt decline", ask: true)
        XCTAssertTrue(app.buttons["确认执行"].waitForExistence(timeout: 8))
        app.buttons["取消任务"].doubleTap()
        XCTAssertTrue(app.staticTexts["设备仍在等待确认，请核对后再操作。"].waitForExistence(timeout: 10))
        app.buttons["拒绝"].tap()
        waitForState("已取消", in: app)
        XCTAssertFalse(app.buttons["taskDelivery"].firstMatch.exists)
    }

    @MainActor func testLegacyDeclineNeedsExplicitStopConsent() throws {
        let app = try launchReport("Continue OMP QA receipt legacy", ask: true)
        XCTAssertTrue(app.buttons["确认执行"].waitForExistence(timeout: 8))
        app.buttons["取消任务"].tap()
        let cancel = app.buttons["取消任务…"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 10))
        cancel.tap()
        app.buttons["返回核对"].firstMatch.tap()
        XCTAssertTrue(app.buttons["确认执行"].exists)
        cancel.tap()
        app.buttons["确认取消并停止"].firstMatch.tap()
        XCTAssertTrue(app.buttons["新对话"].waitForExistence(timeout: 6))
        XCTAssertTrue(app.buttons["确认执行"].waitForNonExistence(timeout: 6))
    }

    @MainActor func testLateApprovalShowsActualCancellation() throws {
        let app = try launchReport("Continue OMP QA receipt expired", ask: true)
        XCTAssertTrue(app.buttons["reviewBanner"].waitForExistence(timeout: 8))
        app.buttons["reviewBanner"].tap()
        XCTAssertTrue(app.buttons["拒绝"].waitForExistence(timeout: 8))
        app.buttons["确认执行"].tap()
        app.buttons["确认执行一次"].firstMatch.tap()
        waitForState("已取消", in: app)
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
