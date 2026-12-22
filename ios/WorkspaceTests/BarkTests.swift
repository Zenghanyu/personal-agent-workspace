import XCTest
@testable import Workspace

final class BarkTests: XCTestCase {
    func testExtractOnlyOfficialDeviceKey() {
        let key = "Sample-Private_Key123456"
        for value in [key, " https://api.day.app/\(key)/这里改为推送内容  \n",
                      "https://api.day.app/\(key)?sound=default", "https://api.day.app/\(key)/one/two"] {
            XCTAssertEqual(BarkKey.parse(value), key)
        }
        for value in ["", "sample", "http://api.day.app/\(key)", "https://api.day.app.other/\(key)",
                      "https://api.day.app@other/\(key)", "https://api.day.app//\(key)",
                      "https://127.0.0.1/\(key)", "https://api.day.app:8000/\(key)", "\(key)\nother",
                      "https://api.day.app/a12345%2F7", String(repeating: "a",count: 129)] {
            XCTAssertNil(BarkKey.parse(value))
        }
    }

    func testOnlyOneExactDeviceAndRequestRoute() throws {
        let client = String(repeating: "1", count: 24)
        let other = String(repeating: "2", count: 24)
        let id = "f726ae87-bbe6-4b13-9ae5-b2231de10738"
        let marker = "13a43bacf7b2544e808d171a73f516cd3c85bed91cf9d24fa0ad07d6174e3a7c"
        let expected = RequestRoute(client: client, kind: .review, id: id)
        let literal = "paw-workspace://review/\(id)/\(marker)"
        let valid = try XCTUnwrap(URL(string: literal))
        XCTAssertEqual(BarkLink.marker(expected), marker)
        XCTAssertEqual(BarkLink(valid, clients: [other, client]), .request(expected))
        XCTAssertNil(BarkLink(valid, clients: [other]))
        for value in [literal + "?allow=1", literal + "#answer", literal + "/",
                      literal.replacingOccurrences(of: "review", with: "job"),
                      literal.replacingOccurrences(of: "review", with: "allow"),
                      literal.replacingOccurrences(of: "review", with: "me@review"),
                      literal.replacingOccurrences(of: "paw-workspace", with: "https")] {
            XCTAssertNil(BarkLink(try XCTUnwrap(URL(string: value)), clients: [client]))
        }
    }

    func testVerificationDoesNotPersistProofOrKey() throws {
        let ticket = String(repeating: "d",count: 24)
        let url = try XCTUnwrap(URL(string: "paw-workspace://verify/\(ticket)/001234"))
        XCTAssertEqual(BarkLink(url,clients: []), .verify(ticket:ticket,code:"001234"))
        XCTAssertNil(BarkLink(try XCTUnwrap(URL(string:"paw-workspace://verify/\(ticket)/1234")),clients:[]))
        let data = try JSONEncoder().encode(BarkTicket(ticket:ticket,expires:Date().timeIntervalSince1970+300))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with:data) as? [String:Any])
        XCTAssertEqual(Set(object.keys), ["ticket","expires"])
    }
}
