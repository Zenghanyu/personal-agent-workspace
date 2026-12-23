import XCTest

#if targetEnvironment(simulator)
@MainActor
final class CoordinationUITests: XCTestCase {
    private let app = XCUIApplication()

    private func open(simulator: String = "Workspace Plan QA") throws {
        guard ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] == simulator else {
            throw XCTSkip("Use the dedicated loopback plan simulator")
        }
        continueAfterFailure = false
        app.launch()
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 10))
    }

    private func item(_ name: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: name).firstMatch
    }

    private func tap(_ name: String, timeout: Double = 8) {
        let button = app.buttons[name].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: timeout),name)
        button.tap()
    }

    private func enter(_ id: String, _ text: String) {
        let field = item(id)
        XCTAssertTrue(field.waitForExistence(timeout: 6), id)
        if !field.isHittable { app.swipeUp() }
        field.tap()
        field.typeText(text)
    }

    private func wait(_ name: String, _ value: String, timeout: Double = 28) {
        let field = item(name)
        let predicate = NSPredicate(format: "label CONTAINS %@", value)
        let check = XCTNSPredicateExpectation(predicate: predicate, object: field)
        XCTAssertEqual(XCTWaiter.wait(for: [check], timeout: timeout), .completed, "\(name) should show \(value)")
    }

    private func activity() {
        app.tabBars.firstMatch.buttons["动态"].tap()
        tap("协作")
    }

    func testHostChoicePreservesOldConversationAndPlan() throws {
        try open(simulator: "Workspace Host Choice QA")
        func message(_ text: String, _ reply: String) {
            enter("prompt", text)
            tap("发送")
            XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label == %@", reply))
                .firstMatch.waitForExistence(timeout: 15), reply)
        }
        message("First", "Alpha First")
        enter("prompt", "Second")
        tap("个人设置")
        if !item("assistantHost").isHittable { app.swipeUp() }
        item("assistantHost").tap()
        tap("chooseHost-Beta")
        tap("设为默认主机")
        let selected = NSPredicate(format: "value == %@", "默认主机")
        let choice = XCTNSPredicateExpectation(predicate: selected, object: item("chooseHost-Beta"))
        XCTAssertEqual(XCTWaiter.wait(for: [choice], timeout: 12), .completed)
        app.navigationBars["默认主机"].buttons.element(boundBy: 0).tap()
        tap("完成")
        wait("originalChatHost", "Alpha", timeout: 6)
        XCTAssertEqual(item("prompt").value as? String, "Second")
        tap("发送")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label == %@", "Alpha Second"))
            .firstMatch.waitForExistence(timeout: 15))
        app.terminate()
        app.launch()
        wait("originalChatHost", "Beta", timeout: 10)
        tap("新对话")
        message("Third", "Beta Third")
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let openButton = system.alerts.buttons.matching(NSPredicate(format: "label IN %@", ["Open", "打开"])).firstMatch
        if openButton.waitForExistence(timeout: 8) { openButton.tap() }
        XCTAssertTrue(app.navigationBars["协作详情"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.staticTexts["Alpha plan"].waitForExistence(timeout: 6))
        app.tabBars.firstMatch.buttons["助手"].tap()
        tap("新对话")
        message("Fourth", "Beta Fourth")
    }

    private func readOlderReply() {
        let read = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "recentReplies-"))
            .element(boundBy: 1)
        XCTAssertTrue(read.waitForExistence(timeout: 12))
        read.tap()
        wait("sessionReply0", "Only original reply", timeout: 15)
        XCTAssertEqual(item("sessionReply0").label, "Only original reply")
        XCTAssertFalse(item("sessionReply1").exists)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "excluded")).firstMatch.exists)
    }

    func testSessionActivity() throws {
        try open(simulator: "Workspace Activity QA")
        app.tabBars.firstMatch.buttons["动态"].tap()
        tap("会话")
        wait("recentSessionStep", "发起工具调用", timeout: 12)
        let options = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "sessionMark-")).firstMatch
        XCTAssertTrue(options.waitForExistence(timeout: 8))
        options.tap()
        tap("置顶会话")
        options.tap()
        tap("添加备注")
        let field = app.alerts.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.typeText("Build 39")
        tap("保存")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Build 39")).firstMatch
            .waitForExistence(timeout: 6))
        app.terminate()
        app.launch()
        app.tabBars.firstMatch.buttons["动态"].tap()
        tap("会话")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Build 39")).firstMatch
            .waitForExistence(timeout: 12))
        options.tap()
        tap("取消置顶")
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "openSession-")).firstMatch.exists)
        tap("recentSessionStep")
        wait("sessionStep0", "收到新消息", timeout: 6)
        wait("sessionStep1", "发起工具调用", timeout: 6)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "excluded")).firstMatch.exists)
        let read = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "recentReplies-")).firstMatch
        XCTAssertTrue(read.waitForExistence(timeout: 5))
        read.tap()
        wait("sessionReply0", "Earlier answer", timeout: 8)
        XCTAssertTrue(app.staticTexts["Build 39"].exists)
        wait("recentSessionStep", "收到工具返回", timeout: 20)
        XCTAssertTrue(item("earlierSessionReplies").waitForExistence(timeout: 5))
        XCTAssertFalse(item("continueOriginalSession").exists)
        wait("recentSessionStep", "本轮结束", timeout: 26)
        wait("sessionReply0", "Current answer", timeout: 8)
        XCTAssertFalse(item("earlierSessionReplies").exists)
        XCTAssertFalse(item("continueOriginalSession").exists)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "excluded")).firstMatch.exists)
        XCTAssertTrue(item("sessionReplyUnavailable").waitForExistence(timeout: 36))
        XCTAssertFalse(item("recentSessionStep").exists)
        XCTAssertFalse(item("sessionReply0").exists)
        XCTAssertFalse(app.staticTexts["Demo"].exists)
        XCTAssertFalse(app.staticTexts["Build 39"].exists)
        tap("关闭")
        XCTAssertFalse(item("recentSessionStep").exists)
        XCTAssertFalse(options.exists)
    }

    func testReadOnlyReplyHasNoHandoff() throws {
        try open(simulator: "Workspace Handoff QA")
        app.tabBars.firstMatch.buttons["动态"].tap()
        tap("会话")
        readOlderReply()
        XCTAssertFalse(item("continueOriginalSession").exists)
        tap("刷新")
        wait("sessionReply0", "Only original reply", timeout: 8)
        XCTAssertFalse(item("continueOriginalSession").exists)
        tap("关闭")
        XCTAssertTrue(item("sessionReply0").waitForNonExistence(timeout: 5))
    }

    func testReplyHandoffKeepsDraftAndApproval() throws {
        try replyHandoff(change: false)
    }

    func testChangedReplyNeedsAnotherSelection() throws {
        try replyHandoff(change: true)
    }

    private func replyHandoff(change: Bool) throws {
        try open(simulator: "Workspace Handoff QA")
        app.tabBars.firstMatch.buttons["助手"].tap()
        tap("新对话")
        tap("executionMode")
        tap("仅下一条先确认")
        enter("prompt", "Only my draft")
        if change {
            tap("选择会话")
        } else {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.025, dy: 0.22)).tap()
            XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 4))
            app.tabBars.firstMatch.buttons["动态"].tap()
            tap("会话")
        }
        readOlderReply()
        tap("continueOriginalSession")
        if change {
            let warning = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "电脑上的会话已经更新"))
            XCTAssertTrue(warning.firstMatch.waitForExistence(timeout: 8))
            wait("sessionReply0", "Updated reply", timeout: 8)
            tap("continueOriginalSession")
        }
        XCTAssertTrue(app.buttons["readOriginalSession"].waitForExistence(timeout: 8))
        XCTAssertEqual(item("prompt").value as? String, "Only my draft")
        XCTAssertTrue(app.buttons["executionMode"].label.contains("下一条先确认"))
        XCTAssertTrue(app.buttons["Studio QA · Demo · OMP"].exists)
        XCTAssertFalse(app.buttons["确认执行"].exists)
        tap("readOriginalSession")
        wait("sessionReply0", change ? "Updated reply" : "Only original reply", timeout: 8)
        XCTAssertFalse(item("continueOriginalSession").exists)
        tap("关闭")
        XCTAssertEqual(item("prompt").value as? String, "Only my draft")
        tap("发送")
        XCTAssertTrue(app.buttons["确认执行"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["executionMode"].label.contains("下一条先确认"))
        tap("取消任务")
        XCTAssertTrue(app.buttons["确认执行"].waitForNonExistence(timeout: 8))
    }

    func testReadRepliesWithoutResume() throws {
        try open(simulator: "Workspace Replies QA")
        app.tabBars.firstMatch.buttons["动态"].tap()
        tap("会话")
        let read = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "recentReplies-")).firstMatch
        XCTAssertTrue(read.waitForExistence(timeout: 15))
        XCTAssertTrue(read.isEnabled)
        XCTAssertFalse(item("sessionReply0").exists)
        read.tap()
        wait("sessionReply0", "QA answer only", timeout: 8)
        XCTAssertEqual(item("sessionReply0").label, "QA answer only")
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "excluded")).firstMatch.exists)
        tap("刷新")
        wait("sessionReply0", "QA answer only", timeout: 8)
        tap("关闭")
        XCTAssertTrue(item("sessionReply0").waitForNonExistence(timeout: 5))
        XCTAssertTrue(read.exists)
    }

    func testAutomaticSessionSelectionAndConflictingTargetKeepsDraft() throws {
        try open()
        app.tabBars.firstMatch.buttons["助手"].tap()
        tap("新对话")
        let text = "Continue Plan Mac QA OMP report"
        enter("prompt", text)
        tap("发送")
        wait("taskDelivery", "QA · OMP", timeout: 18)
        let both = "Continue Plan Mac QA and Plan Host QA"
        enter("prompt", both)
        tap("发送")
        let warning = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "匹配到多台电脑")).firstMatch
        XCTAssertTrue(warning.waitForExistence(timeout: 8))
        XCTAssertEqual(item("prompt").value as? String, both)
        XCTAssertTrue(app.buttons["选择会话"].firstMatch.exists)
        XCTAssertFalse(app.staticTexts["Host test complete"].exists)
        tap("新对话")
        enter("prompt", "Summarize the OMP project")
        tap("发送")
        wait("replyText", "Host test complete", timeout: 14)
        XCTAssertFalse(item("taskDelivery").exists)
    }

    func testAssistantOffersOnlyTheBusySessionAndKeepsTheDraftUntilRegistration() throws {
        try open()
        app.tabBars.firstMatch.buttons["助手"].tap()
        tap("新对话")
        enter("prompt", "Begin fixture turn")
        tap("发送")
        wait("replyText", "Fixture turn active", timeout: 17)
        app.terminate()
        app.launch()
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 10))
        app.tabBars.firstMatch.buttons["助手"].tap()
        tap("新对话")
        let message = "Continue Plan Mac QA OMP inspect worksheet"
        enter("prompt", message)
        tap("发送")
        wait("waitTarget", "Plan Mac QA · QA · OMP", timeout: 15)
        XCTAssertEqual(item("prompt").value as? String, message)
        tap("reviewSessionWait")
        wait("startPlan", "登记 1 步", timeout: 8)
        XCTAssertTrue(app.staticTexts[message].exists)
        tap("返回修改")
        XCTAssertTrue(item("reviewSessionWait").waitForExistence(timeout: 6))
        XCTAssertEqual(item("prompt").value as? String, message)
        let prompt = item("prompt")
        prompt.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.82)).tap()
        prompt.typeText(" again")
        XCTAssertEqual(prompt.value as? String, message + " again")
        XCTAssertTrue(item("reviewSessionWait").waitForNonExistence(timeout: 5))
        tap("发送")
        tap("reviewSessionWait")
        XCTAssertTrue(app.staticTexts[message + " again"].waitForExistence(timeout: 6))
        tap("startPlan")
        wait("planStage", "等待会话空闲")
        wait("stepState0", "等待会话空闲")
        XCTAssertFalse(item("openStep0").exists)
        app.tabBars.firstMatch.buttons["助手"].tap()
        XCTAssertNotEqual(item("prompt").value as? String, message + " again")
        tap("新对话")
        enter("prompt", "End fixture turn")
        tap("发送")
        wait("replyText", "Fixture turn ended", timeout: 14)
        app.tabBars.firstMatch.buttons["动态"].tap()
        wait("planStage", "已完成", timeout: 36)
        wait("stepOutput0", "result")
        tap("openStep0")
        XCTAssertTrue(app.staticTexts[message + " again"].waitForExistence(timeout: 7))
        wait("taskDelivery", "QA · OMP")
    }

    func testPinnedAgentCannotSendACommandForADifferentTool() throws {
        try open()
        app.tabBars.firstMatch.buttons["助手"].tap()
        tap("新对话")
        enter("prompt", "Continue Plan Mac QA OMP review")
        tap("发送")
        wait("taskDelivery", "QA · OMP", timeout: 24)
        let text = "Continue Codex CLI"
        enter("prompt", text)
        tap("发送")
        let warning = app.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@", "工具和当前会话不同")).firstMatch
        XCTAssertTrue(warning.waitForExistence(timeout: 8))
        XCTAssertEqual(item("prompt").value as? String, text)
        XCTAssertFalse(item("reviewSessionWait").exists)
    }

    func testSingleStepFollowUpSurvivesRelaunchAndFollowsCancellation() throws {
        try open()
        let parent = "Parent" + String(UUID().uuidString.prefix(5))
        let child = "Next" + String(UUID().uuidString.prefix(5))
        func reopenPlans() {
            app.terminate()
            app.launch()
            XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 8))
            activity()
        }
        func enable(_ id: String) {
            let toggle = app.switches[id].firstMatch
            XCTAssertTrue(toggle.waitForExistence(timeout: 6), id)
            if !toggle.isHittable { app.swipeUp() }
            XCTAssertTrue(toggle.isEnabled)
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()
            XCTAssertEqual(toggle.value as? String, "1")
        }
        func addStep(_ tool: String, title: String) {
            tap("newPlan", timeout: 18)
            tap("addPlanStep")
            tap("choosePlanTarget")
            tap("pickAgent-" + tool)
            if tool == "OMP" { enable("waitForIdle") }
            enter("stepPrompt", "Synthetic " + title)
            tap("saveStep")
            enter("planTitle", title + "\n")
            XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        }
        activity()
        addStep("OMP", title: parent)
        enable("schedulePlan")
        tap("reviewPlan")
        XCTAssertTrue(app.staticTexts["等待此会话空闲，不会改派"].firstMatch.waitForExistence(timeout: 6))
        tap("startPlan")
        wait("planStage", "已预约")
        reopenPlans()
        addStep("OpenClaw", title: child)
        XCTAssertFalse(item("reviewPlan").isEnabled)
        if !item("choosePreviousPlan").isHittable { app.swipeUp() }
        tap("choosePreviousPlan")
        tap("previousPlan-" + parent)
        tap("reviewPlan")
        wait("startPlan", "登记", timeout: 6)
        tap("startPlan")
        wait("planStage", "等待前置计划")
        wait("stepState0", "等待前置计划")
        reopenPlans()
        tap("openPlan-" + child)
        wait("planStage", "等待前置计划")
        XCTAssertFalse(item("openStep0").exists)
        reopenPlans()
        tap("openPlan-" + parent)
        tap("cancelPlan")
        tap("取消整个计划")
        wait("planStage", "已取消")
        reopenPlans()
        tap("openPlan-" + child)
        wait("planStage", "已取消")
        XCTAssertFalse(item("openStep0").exists)
    }

    func testBusySessionWaitsForAnExplicitEndBeforeRequestingApproval() throws {
        try open()
        let title = "Idle" + String(UUID().uuidString.prefix(5))
        func externalTurn(_ active: Bool) {
            app.tabBars.firstMatch.buttons["助手"].tap()
            tap("新对话")
            enter("prompt", active ? "Begin fixture turn" : "End fixture turn")
            tap("发送")
            wait("replyText", active ? "Fixture turn active" : "Fixture turn ended", timeout: 16)
            app.terminate()
            app.launch()
            XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 9))
            activity()
        }
        externalTurn(true)
        tap("newPlan", timeout: 16)
        tap("addPlanStep")
        tap("choosePlanTarget")
        wait("pickAgent-OMP", "工作中", timeout: 10)
        tap("pickAgent-OMP")
        let idle = app.switches["waitForIdle"].firstMatch
        XCTAssertTrue(idle.waitForExistence(timeout: 6))
        XCTAssertEqual(idle.value as? String, "1")
        XCTAssertFalse(idle.isEnabled)
        let confirm = app.switches["askStep"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        if (confirm.value as? String) != "1" {
            confirm.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()
        }
        enter("stepPrompt", "Verify the report")
        tap("saveStep")
        enter("planTitle", title + "\n")
        tap("reviewPlan")
        tap("startPlan")
        wait("planStage", "等待会话空闲")
        wait("stepState0", "等待会话空闲")
        XCTAssertFalse(item("openStep0").exists)
        externalTurn(false)
        tap("openPlan-" + title)
        wait("stepState0", "需要确认")
        XCTAssertFalse(item("stepOutput0").exists)
        tap("cancelPlan")
        tap("取消整个计划")
        wait("planStage", "已取消")
    }

    func testScheduledPlanWaitsAcrossRelaunchAndCancels() throws {
        try open()
        activity()
        tap("newPlan", timeout: 18)
        enter("planPrompt","OMP review then OpenClaw plan")
        tap("suggestPlan")
        XCTAssertTrue(item("draftStep1").waitForExistence(timeout: 8))
        let title = "Later" + UUID().uuidString.prefix(5)
        enter("planTitle", String(title) + "\n")
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 4))
        let schedule = app.switches["schedulePlan"].firstMatch
        XCTAssertTrue(schedule.waitForExistence(timeout: 5))
        if !schedule.isHittable { app.swipeUp() }
        XCTAssertTrue(schedule.isEnabled)
        schedule.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()
        XCTAssertEqual(schedule.value as? String, "1")
        tap("reviewPlan")
        wait("startPlan", "预约", timeout: 5)
        tap("startPlan")
        wait("planStage", "已预约")
        wait("stepState0", "等待预约时间")
        app.terminate()
        app.launch()
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 8))
        activity()
        tap("openPlan-" + String(title))
        wait("planStage", "已预约")
        tap("cancelPlan")
        tap("取消整个计划")
        wait("planStage", "已取消")
        XCTAssertFalse(item("openStep0").exists)
    }

    func testUpdatedSessionStopsPlanDuringRegistration() throws {
        try open()
        activity()
        tap("newPlan")
        enter("planPrompt", "OMP check then OpenClaw draft")
        tap("suggestPlan")
        XCTAssertTrue(item("draftStep1").waitForExistence(timeout: 8))
        let title = "QA stale " + UUID().uuidString.prefix(6)
        enter("planTitle", title)
        tap("reviewPlan")
        XCTAssertTrue(item("checkPlanSession").waitForExistence(timeout: 6))
        tap("startPlan")
        XCTAssertTrue(app.staticTexts["电脑上的会话已经更新，请核对最新状态后再继续。"].waitForExistence(timeout: 10))
        tap("返回核对")
        XCTAssertTrue(item("draftStep0").waitForExistence(timeout: 5))
        XCTAssertTrue(item("draftStep0").label.contains("OMP"))
        XCTAssertTrue(item("draftStep1").label.contains("OpenClaw"))
        tap("取消")
        tap("openPlan-" + title, timeout: 28)
        wait("planStage", "已取消")
    }

    func testDetachedPlanAcrossRelaunch() throws {
        try open()
        app.tabBars.firstMatch.buttons["助手"].tap()
        let text = "OMP slow check then OpenClaw draft"
        enter("prompt",text)
        tap("executionMode")
        tap("composePlan")
        tap("suggestPlan")
        XCTAssertTrue(item("draftStep1").waitForExistence(timeout: 8))
        XCTAssertTrue(item("draftStep0").label.contains("OMP"))
        XCTAssertTrue(item("draftStep1").label.contains("OpenClaw"))
        let title = "QA" + UUID().uuidString.prefix(5)
        enter("planTitle",String(title))
        tap("reviewPlan")
        tap("startPlan")
        XCTAssertTrue(item("planStage").waitForExistence(timeout: 10))
        wait("stepState0","执行中",timeout:16)
        app.terminate()
        app.launch()
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 8))
        activity()
        tap("openPlan-" + String(title))
        wait("planStage","已完成")
        wait("stepOutput0","result")
        wait("stepOutput1","Host test complete")
        tap("openStep0")
        XCTAssertTrue(app.staticTexts["OMP slow check"].waitForExistence(timeout: 7))
    }

    func testPauseThenApproveInAssistantAndResume() throws {
        try open()
        activity()
        tap("newPlan")
        enter("planPrompt","OMP review then OpenClaw plan")
        tap("suggestPlan")
        tap("draftStep0")
        let confirm = app.switches["askStep"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        if (confirm.value as? String) != "1" {
            confirm.coordinate(withNormalizedOffset: CGVector(dx:0.91,dy:0.5)).tap()
        }
        XCTAssertEqual(confirm.value as? String,"1")
        tap("saveStep")
        wait("draftStep0","先确认",timeout: 5)
        let title = "Ask" + UUID().uuidString.prefix(5)
        enter("planTitle",String(title))
        tap("reviewPlan")
        tap("startPlan")
        wait("stepState0","需要确认")
        tap("pausePlan")
        wait("planStage","已暂停",timeout: 9)
        tap("openStep0")
        XCTAssertTrue(app.staticTexts["QA"].waitForExistence(timeout: 9))
        XCTAssertTrue(app.staticTexts["OMP review"].exists)
        tap("确认执行")
        tap("确认执行一次")
        XCTAssertTrue(app.buttons["确认执行一次"].waitForNonExistence(timeout: 6))
        app.tabBars.firstMatch.buttons["动态"].tap()
        if !item("planStage").waitForExistence(timeout: 3) { tap("openPlan-" + String(title)) }
        wait("stepState0","已完成")
        wait("stepState1","计划已暂停",timeout: 8)
        XCTAssertFalse(item("stepOutput1").exists)
        tap("resumePlan")
        wait("planStage","已完成")
        wait("stepOutput1","Host test complete")
    }

    func testLocalSummaryFindsExactFilesAndPreviewsOnlyBoardStatus() throws {
        try open()
        activity()
        tap("newPlan", timeout: 16)
        enter("planPrompt", "OMP inspect private worksheet then OpenClaw draft private bulletin")
        tap("suggestPlan")
        XCTAssertTrue(item("draftStep1").waitForExistence(timeout: 8))
        enter("planTitle", "InternalRelease\n")
        tap("reviewPlan")
        tap("startPlan")
        wait("planStage", "已完成", timeout: 38)
        tap("planReport")
        wait("reportAnswer0", "result")
        wait("reportAnswer1", "Host test complete")
        wait("taskDelivery", "QA · OMP")
        tap("taskDelivery")
        wait("deliveryTool", "OMP", timeout: 10)
        wait("deliveryProject", "QA", timeout: 10)
        tap("关闭")
        tap("reviewPlanDiagnosis")
        wait("planDiagnosisText", "依赖步骤 1")
        let text = item("planDiagnosisText").label
        for sensitive in ["InternalRelease", "OMP", "QA", "OpenClaw", "private", "result", "Host test complete", "项目报告"] {
            XCTAssertFalse(text.contains(sensitive), sensitive)
        }
        tap("取消")
        XCTAssertTrue(item("planDiagnosisText").waitForNonExistence(timeout: 5))
        tap("reviewPlanDiagnosis")
        tap("sendPlanDiagnosis")
        wait("replyText", "Host test complete", timeout: 15)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "依赖步骤 1")).firstMatch.exists)
    }

    func testReportDropsDisconnectedResultsAndReloadsWithoutPullingToRefresh() throws {
        try open()
        activity()
        tap("newPlan", timeout: 16)
        enter("planPrompt", "OMP inspect files then OpenClaw fixture outage")
        tap("suggestPlan")
        XCTAssertTrue(item("draftStep1").waitForExistence(timeout: 8))
        tap("reviewPlan")
        tap("startPlan")
        wait("planStage", "已完成", timeout: 38)
        tap("planReport")
        wait("reportAnswer0", "result")
        wait("taskDelivery", "QA · OMP")
        wait("reportMissing0", "连接恢复", timeout: 35)
        XCTAssertFalse(item("reportAnswer0").exists)
        XCTAssertFalse(item("taskDelivery").exists)
        wait("reportAnswer1", "Host test complete", timeout: 6)
        wait("reportAnswer0", "result", timeout: 28)
        wait("taskDelivery", "QA · OMP", timeout: 8)
    }

    func testReportRoutesQuestionToTheCorrectAssistantTask() throws {
        try open()
        activity()
        tap("newPlan", timeout: 16)
        enter("planPrompt", "OMP fixture question then OpenClaw check")
        tap("suggestPlan")
        XCTAssertTrue(item("draftStep1").waitForExistence(timeout: 8))
        let title = "Question" + String(UUID().uuidString.prefix(5))
        enter("planTitle", title + "\n")
        tap("reviewPlan")
        tap("startPlan")
        wait("stepState0", "需要回答")
        tap("planReport")
        wait("reportState0", "需要回答")
        wait("openReportStep0", "到助手处理")
        tap("openReportStep0")
        XCTAssertTrue(app.staticTexts["Choose a report format"].waitForExistence(timeout: 14))
        XCTAssertTrue(app.staticTexts["Plan Mac QA"].exists)
        XCTAssertTrue(app.staticTexts["QA"].exists)
        XCTAssertTrue(app.staticTexts["OMP · 手机任务"].exists)
        tap("Markdown")
        tap("发送回答")
        XCTAssertTrue(app.buttons["发送回答"].waitForNonExistence(timeout: 8))
        app.tabBars.firstMatch.buttons["动态"].tap()
        if !item("planStage").waitForExistence(timeout: 4) { tap("openPlan-" + title) }
        wait("planStage", "已完成", timeout: 35)
        wait("stepOutput0", "result")
        wait("stepOutput1", "Host test complete")
    }

    func testAnApprovalNeverAnswersTheNextRequestInTheSameTurn() throws {
        try open()
        app.tabBars.firstMatch.buttons["助手"].tap()
        tap("新对话")
        enter("prompt", "Continue Plan Mac QA OMP fixture double consent")
        tap("发送")
        tap("reviewBanner", timeout: 20)
        XCTAssertTrue(app.staticTexts["Synthetic first request"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Plan Mac QA"].exists)
        XCTAssertTrue(app.staticTexts["No external action"].exists)
        tap("允许本次操作")
        XCTAssertTrue(app.buttons["返回核对"].waitForExistence(timeout: 6))
        tap("仅允许这一次")
        XCTAssertTrue(app.staticTexts["Synthetic first request"].waitForNonExistence(timeout: 8))
        tap("reviewBanner", timeout: 20)
        XCTAssertTrue(app.staticTexts["Synthetic second request"].waitForExistence(timeout: 10))
        tap("拒绝")
        wait("taskDelivery", "QA · OMP", timeout: 20)
    }

    func testReportRoutesPermissionAndRejectsWithoutStartingDependentWork() throws {
        try open()
        activity()
        tap("newPlan", timeout: 16)
        enter("planPrompt", "OMP fixture permission then OpenClaw dependent work")
        tap("suggestPlan")
        XCTAssertTrue(item("draftStep1").waitForExistence(timeout: 8))
        let title = "Permission" + String(UUID().uuidString.prefix(5))
        enter("planTitle", title + "\n")
        tap("reviewPlan")
        tap("startPlan")
        wait("stepState0", "请求授权")
        tap("planReport")
        wait("reportState0", "请求授权")
        wait("openReportStep0", "到助手处理")
        tap("openReportStep0")
        XCTAssertTrue(app.staticTexts["Review publication"].waitForExistence(timeout: 14))
        for label in ["Plan Mac QA", "QA", "OMP · 手机任务", "Synthetic report only"] {
            XCTAssertTrue(app.staticTexts[label].exists, label)
        }
        tap("允许本次操作")
        XCTAssertTrue(app.buttons["仅允许这一次"].waitForExistence(timeout: 6))
        tap("返回核对")
        XCTAssertTrue(app.buttons["仅允许这一次"].waitForNonExistence(timeout: 6))
        XCTAssertTrue(app.staticTexts["Synthetic report only"].exists)
        tap("拒绝")
        XCTAssertTrue(app.buttons["拒绝"].waitForNonExistence(timeout: 8))
        app.tabBars.firstMatch.buttons["动态"].tap()
        if !item("planStage").waitForExistence(timeout: 4) { tap("openPlan-" + title) }
        wait("planStage", "需要处理")
        wait("stepState1", "前置步骤未完成")
        XCTAssertFalse(item("openStep1").exists)
        tap("cancelPlan")
        tap("取消整个计划")
        wait("planStage", "已取消")
    }

    func testManualStepsRetryAndCancel() throws {
        try open()
        activity()
        tap("newPlan")
        tap("addPlanStep")
        tap("choosePlanTarget")
        tap("pickAgent-OMP")
        enter("stepPrompt","Please fail this QA test")
        tap("saveStep")
        tap("addPlanStep")
        tap("choosePlanTarget")
        tap("pickAgent-OpenClaw")
        enter("stepPrompt","Do not start")
        tap("saveStep")
        wait("draftStep1","等待步骤 1",timeout:5)
        tap("reviewPlan")
        tap("startPlan")
        wait("planStage","需要处理")
        wait("stepState1","前置步骤未完成")
        tap("planReport")
        wait("reportIssue0", "步骤 1")
        XCTAssertTrue(app.staticTexts["另有 1 步在等待前置步骤成功。"].waitForExistence(timeout: 5))
        tap("dismissReport")
        tap("retryStep0")
        tap("申请重试")
        wait("stepState0","需要确认")
        tap("planReport")
        wait("reportIssue0", "到助手查看并确认")
        XCTAssertFalse(item("reportAnswer0").exists)
        tap("dismissReport")
        tap("cancelPlan")
        tap("取消整个计划")
        wait("planStage","已取消")
        XCTAssertFalse(item("openStep1").exists)
    }
}
#endif
