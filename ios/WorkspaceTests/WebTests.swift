import XCTest
import WebKit
@testable import Workspace

final class WebTests: XCTestCase {
    @MainActor
    func testSchemeRestriction() throws {
        for value in ["http://project/", "https://example.net", "workspace-preview://other/",
                      "workspace-preview://me@project/file", "workspace-preview://project:1050/file",
                      "workspace-preview://project//other/path"] {
            XCTAssertNil(SiteReader.path(URLRequest(url: try XCTUnwrap(URL(string: value)))))
        }
        var request = URLRequest(url: try XCTUnwrap(URL(string: "workspace-preview://project/a%20b?i=5#frag")))
        XCTAssertEqual(SiteReader.path(request), "/a%20b?i=5")
        request.httpMethod = "POST"
        XCTAssertNil(SiteReader.path(request))
    }

    #if targetEnvironment(simulator)
    @MainActor
    func testLoopbackPreview() async throws {
        let input = URL.cachesDirectory.appending(path: "WorkspaceWebTest.json")
        guard FileManager.default.fileExists(atPath: input.path) else {
            throw XCTSkip("Optional loopback preview fixture missing")
        }
        let bytes = try Data(contentsOf: input)
        try FileManager.default.removeItem(at: input)
        let invite = try Invitation.parse(String(decoding: bytes, as: UTF8.self))
        guard try invite.address.checkedURL().host == "127.0.0.1", invite.grants == ["preview"] else {
            throw NodeError.invite
        }
        let (device, token, _) = try await Node.enroll(invite, name: "preview-simulator")
        let node = try Node(device.address, token: token)
        do {
            let list = try await node.sites()
            let site = try XCTUnwrap(list.first { $0.project == "web-fixture" })
            XCTAssertTrue(site.discovered)
            let (data, mime) = try await node.resource(site, path: "/asset.css")
            XCTAssertEqual(mime, "text/css")
            XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("rgb(27, 95, 240)"))
            for scripting in [false, true] {
                let reader = SiteReader(node: node, site: site, scripts: scripting)
                let web = reader.browser()
                defer { reader.stop() }
                for _ in 0..<120 {
                    if !reader.loading { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
                XCTAssertFalse(reader.loading)
                XCTAssertFalse(reader.failed)
                XCTAssertEqual(web.title, "Preview ready")
                guard !reader.failed else { throw NodeError.reply }
                let text = try await web.evaluateJavaScript("document.getElementById('title').textContent")
                let color = try await web.evaluateJavaScript("getComputedStyle(document.getElementById('title')).color")
                XCTAssertEqual(text as? String, scripting ? "Interactive" : "Workspace")
                XCTAssertEqual(color as? String, "rgb(27, 95, 240)")
                let image = try await web.evaluateJavaScript("document.images[0].naturalWidth")
                XCTAssertEqual(image as? Int, 0)
                web.load(URLRequest(url: SiteReader.start.appending(path: "more.html")))
                for _ in 0..<80 {
                    if web.title == "Second" { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
                XCTAssertEqual(web.title, "Second")
            }
        } catch {
            try? await node.delete("pair")
            throw error
        }
        try await node.delete("pair")
    }
    #endif
}
