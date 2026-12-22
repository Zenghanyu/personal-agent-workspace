import XCTest
@testable import Workspace

final class ExecutionRulesTests: XCTestCase {
    private let address = NodeAddress(endpoint: "https://127.0.0.1:17473", pin: String(repeating: "a", count: 64))
    private func device(_ name: String) -> Device {
        Device(id:name, name:name, role:"primary", platform:"Darwin", client:name, address:address,
               grants:["resume","sessions","chat"])
    }

    func testProjectSpecificityAndIsolation() throws {
        let desktop = device("a"), server = device("b")
        var rules = ExecutionRules()
        rules.set(.automatic,client:"a",action:"resume")
        rules.set(.ask,client:"a",action:"resume",project:"restricted")
        XCTAssertFalse(rules.automatic(desktop,action:"resume",project:"restricted",fallback:true))
        XCTAssertTrue(rules.automatic(desktop,action:"resume",project:"open",fallback:false))
        XCTAssertFalse(rules.automatic(server,action:"resume",project:"open",fallback:false))
        XCTAssertFalse(rules.automatic(desktop,action:"resume",fallback:true))
        XCTAssertTrue(rules.automatic(desktop,action:"chat",fallback:true))
        XCTAssertFalse(rules.automatic(desktop,action:"terminal",fallback:true))
        let data = try JSONEncoder().encode(rules)
        XCTAssertFalse(String(decoding:data,as:UTF8.self).contains("restricted"))
        XCTAssertEqual(try JSONDecoder().decode(ExecutionRules.self,from:data),rules)
    }

    func testTemporaryApprovalAndModes() {
        let user = ApprovalPlan(mode:.autonomous,requestConfirmation:true,action:"resume",allowed:true)
        XCTAssertEqual(user.mode,.assisted)
        XCTAssertTrue(user.asks)
        XCTAssertTrue(user.automatic.isEmpty)
        XCTAssertFalse(ApprovalPlan(mode:.autonomous,requestConfirmation:false,action:"resume",allowed:false).asks)
        XCTAssertTrue(ApprovalPlan(mode:.assisted,requestConfirmation:false,action:"chat",allowed:true).asks)
        XCTAssertTrue(ApprovalPlan(mode:.custom,requestConfirmation:false,action:"chat",allowed:false).asks)
        XCTAssertEqual(ApprovalPlan(mode:.custom,requestConfirmation:false,action:"resume",allowed:true).automatic,["resume"])
    }

    func testNoRetryCanRelaxPolicy() {
        let request = Submission(thread:"abcd",prompt:"Hello",ref:"ref",mode:.custom,
                                 automatic:["resume"],project:"Workspace",collect:true)
        let safer = request.restrictedForRetry(.init(mode:.custom,requestConfirmation:false,action:"resume",allowed:false),
                                               stillCollecting:false)
        XCTAssertEqual(safer.id,request.id)
        XCTAssertEqual(safer.project,"Workspace")
        XCTAssertFalse(safer.wouldStart)
        XCTAssertFalse(safer.collect)
        let again = safer.restrictedForRetry(.init(mode:.autonomous,requestConfirmation:false,action:"resume",allowed:true),
                                             stillCollecting:true)
        XCTAssertFalse(again.wouldStart)
        XCTAssertFalse(again.collect)
    }

    func testScopeDowngradeAndForget() {
        var laptop = device("a"), rules = ExecutionRules()
        rules.set(.automatic,client:"a",action:"resume",project:"tools")
        rules.set(.ask,client:"a",action:"chat")
        laptop.grants = ["sessions"]
        XCTAssertFalse(rules.automatic(laptop,action:"resume",project:"tools",fallback:true))
        rules.revoked(["resume"],client:"a")
        XCTAssertEqual(rules.rule(client:"a",action:"resume",project:"tools"),.ask)
        XCTAssertEqual(rules.rule(client:"a",action:"chat"),.ask)
        rules.forget("a")
        XCTAssertFalse(rules.hasRules("a"))
    }

    @MainActor func testPersistenceAndPairing() throws {
        let suite = "test.rules." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName:suite))
        defer { defaults.removePersistentDomain(forName:suite) }
        let source = device("test")
        defaults.set(try JSONEncoder().encode([source]),forKey:"workspace.pairedDevices.v1")
        let fleet = Fleet(defaults:defaults)
        fleet.changeRules(for:source) { $0.set(.ask,client:source.client,action:"chat") }
        let restored = Fleet(defaults:defaults)
        XCTAssertTrue(restored.approval(for:source,action:"chat",mode:.custom,fallback:true).asks)
        let stranger = device("new")
        fleet.changeRules(for:stranger) { $0.set(.automatic,client:"new",action:"chat") }
        XCTAssertFalse(fleet.executionRules.hasRules("new"))
    }
}
