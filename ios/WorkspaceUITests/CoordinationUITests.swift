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
        tap("retryStep0")
        tap("申请重试")
        wait("stepState0","需要确认")
        tap("cancelPlan")
        tap("取消整个计划")
        wait("planStage","已取消")
        XCTAssertFalse(item("openStep1").exists)
    }
}
#endif
