import XCTest
@testable import Workspace

final class AssistantProfileTests: XCTestCase {
    private let version = String(repeating:"a",count:32)

    func testProfileValidationAndClearing() throws {
        let settings = AssistantProfile(version:version,model:"default",defaultModel:"deepseek/deepseek-flash",
                                        enabled:false,notes:"",choices:["default","deepseek/deepseek-v4-pro"])
        try settings.validate()
        var edits = settings.edits
        edits.enabled = true
        XCTAssertFalse(edits.valid)
        edits.notes = String(repeating:"模",count:1800)
        XCTAssertTrue(edits.valid)
        edits.notes += "a"
        XCTAssertFalse(edits.valid)
        XCTAssertThrowsError(try AssistantProfile(version:version,model:"custom",defaultModel:"gateway",
            enabled:false,notes:"",choices:["default"]).validate())
    }

    func testUsageBoundsAndMissingRates() throws {
        let row = ModelUsage(model:"unknown",completed:3,reported:1,tokens:151,inputs:0,outputs:0,cached:0,
                             cacheReports:0,priced:0,low:0,high:0,seconds:8)
        XCTAssertEqual(row.estimate,"暂无费用明细")
        let report = UsageReport(days:7,currency:"USD",priceVersion:"fixture",models:[row])
        try report.validate(days:7)
        XCTAssertThrowsError(try report.validate(days:90))
        let bad = UsageReport(days:7,currency:"USD",priceVersion:"fixture",models:[row,row])
        XCTAssertThrowsError(try bad.validate(days:7))
        let paid = ModelUsage(model:"deepseek/deepseek-flash",completed:1,reported:1,tokens:40,
                              inputs:28,outputs:12,cached:8,cacheReports:1,priced:1,low:21874,high:43748,seconds:6)
        XCTAssertTrue(paid.estimate.contains("$"))
        XCTAssertTrue(paid.estimate.contains("–"))
    }

    func testOmitMemoryPersistsAcrossNetworkRetryAndRegeneration() throws {
        let item = Submission(thread:"t",prompt:"test",ref:nil,mode:.assisted,automatic:[],omitMemory:true)
        let retry = item.restrictedForRetry(.init(mode:.autonomous,requestConfirmation:false,
                                                    action:"chat",allowed:true),stillCollecting:false)
        let json = try JSONSerialization.jsonObject(with:JSONEncoder().encode(retry)) as? [String:Any]
        XCTAssertEqual(json?["omitMemory"] as? Bool,true)
        let job = WorkItem(id:"one",thread:"t",prompt:"test",action:"chat",mode:"assisted",state:"completed",
                           ref:nil,project:nil,result:"ready",error:nil,created:1,updated:2,started:1,tokens:4,
                           omitMemory:true)
        let result = try XCTUnwrap(job.regenerate(in: .init(thread:"t",deviceID:"host"),mode:.custom,automaticChat:true))
        XCTAssertTrue(result.omitMemory)
    }
}
