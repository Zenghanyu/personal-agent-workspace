import SwiftUI
import WebKit

struct ProjectSite: Decodable, Identifiable, Equatable, Sendable {
    let id, name: String
    let port: Int
    let project: String?
    let discovered: Bool
}

extension Node {
    func sites() async throws -> [ProjectSite] { try await get("previews") }

    func resource(_ site: ProjectSite, path: String) async throws -> (Data, String) {
        guard site.id.count == 32, site.id.allSatisfy({ $0.isHexDigit && $0.isASCII }) else {
            throw NodeError.reply
        }
        let req = request("previews/\(site.id)/resource", query: [.init(name: "path", value: path)])
        let (data, response) = try await session.data(for: req)
        try validate(response, data)
        guard data.count <= 4 * 1024 * 1024, let mime = response.mimeType else { throw NodeError.reply }
        return (data, mime)
    }
}

@MainActor
final class SiteReader: NSObject, WKURLSchemeHandler, WKNavigationDelegate, ObservableObject {
    static let start = URL(string: "workspace-preview://project/")!
    let node: Node
    let site: ProjectSite
    let scripts: Bool
    @Published private(set) var loading = true
    @Published private(set) var failed = false
    @Published private(set) var back = false
    private var requests: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var setup: Task<Void, Never>?
    private(set) weak var webView: WKWebView?

    init(node: Node, site: ProjectSite, scripts: Bool) {
        self.node = node
        self.site = site
        self.scripts = scripts
    }

    static func path(_ request: URLRequest) -> String? {
        guard request.httpMethod == "GET", let url = request.url,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == start.scheme, parts.host == start.host,
              parts.user == nil, parts.password == nil, parts.port == nil,
              !parts.percentEncodedPath.hasPrefix("//") else { return nil }
        let path = parts.percentEncodedPath.isEmpty ? "/" : parts.percentEncodedPath
        return path + (parts.percentEncodedQuery.map { "?" + $0 } ?? "")
    }

    func browser() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = scripts
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.setURLSchemeHandler(self, forURLScheme: "workspace-preview")
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = self
        view.allowsBackForwardNavigationGestures = true
        view.allowsLinkPreview = false
        webView = view
        setup = Task { [weak self, weak view] in
            do {
                let rules = """
                [
                  {"trigger":{"url-filter":".*"},"action":{"type":"block"}},
                  {"trigger":{"url-filter":"^workspace-preview://project/"},"action":{"type":"ignore-previous-rules"}},
                  {"trigger":{"url-filter":"^data:"},"action":{"type":"ignore-previous-rules"}}
                ]
                """
                let filter = try await WKContentRuleListStore.default().compileContentRuleList(
                    forIdentifier: "workspace-private-preview-1", encodedContentRuleList: rules)
                guard !Task.isCancelled, let view, let filter else { return }
                view.configuration.userContentController.add(filter)
                view.load(URLRequest(url: Self.start))
            } catch {
                self?.failed = true
                self?.loading = false
            }
        }
        return view
    }

    func stop() {
        setup?.cancel()
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        for task in requests.values { task.cancel() }
        requests.removeAll()
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let path = Self.path(urlSchemeTask.request), let url = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(URLError(.unsupportedURL))
            return
        }
        let id = ObjectIdentifier(urlSchemeTask)
        requests[id] = Task { [weak self] in
            guard let self else { return }
            defer { requests[id] = nil }
            do {
                let (data, mime) = try await node.resource(site, path: path)
                guard !Task.isCancelled, requests[id] != nil else { return }
                let scriptPolicy = scripts ? "workspace-preview: 'unsafe-inline'" : "'none'"
                let csp = [
                    "default-src 'none'", "base-uri 'none'", "object-src 'none'", "frame-src 'none'",
                    "form-action 'none'", "style-src workspace-preview: 'unsafe-inline'",
                    "connect-src workspace-preview:", "script-src \(scriptPolicy)",
                    "img-src workspace-preview: data:", "font-src workspace-preview: data:"
                ].joined(separator: "; ")
                guard let header = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": mime, "Content-Length": String(data.count),
                                   "Content-Security-Policy": csp, "Cache-Control": "no-store",
                                   "Referrer-Policy": "no-referrer", "X-Content-Type-Options": "nosniff"]) else {
                    throw NodeError.reply
                }
                urlSchemeTask.didReceive(header)
                guard requests[id] != nil else { return }
                urlSchemeTask.didReceive(data)
                if requests[id] != nil { urlSchemeTask.didFinish() }
            } catch {
                if !Task.isCancelled, requests[id] != nil {
                    urlSchemeTask.didFailWithError(URLError(.resourceUnavailable))
                }
            }
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        requests.removeValue(forKey: ObjectIdentifier(urlSchemeTask))?.cancel()
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let local = action.targetFrame?.isMainFrame == true && Self.path(action.request) != nil
        decisionHandler(local && !action.shouldPerformDownload ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        loading = true
        failed = false
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loading = false
        back = webView.canGoBack
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if (error as NSError).code != NSURLErrorCancelled { loading = false; failed = true }
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        self.webView(webView, didFail: navigation, withError: error)
    }
}

private struct SiteSurface: UIViewRepresentable {
    let reader: SiteReader
    func makeCoordinator() -> SiteReader { reader }
    func makeUIView(context: Context) -> WKWebView { reader.browser() }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
    static func dismantleUIView(_ uiView: WKWebView, coordinator: SiteReader) { coordinator.stop() }
}

private struct SitePage: View {
    let device: Device
    let site: ProjectSite
    @Environment(\.scenePhase) private var phase
    @EnvironmentObject private var fleet: Fleet
    @State private var scripts = false
    @State private var revision = 0

    var body: some View {
        Group {
            if phase == .active, fleet.online[device.id]?.grants.contains("preview") == true,
               let node = try? Node(device) {
                WebPanel(node: node, site: site, scripts: scripts).id("\(scripts)-\(revision)")
            } else {
                ContentUnavailableView("预览已暂停", systemImage: "network.slash",
                    description: Text("请检查设备连接和网页预览权限。"))
            }
        }
        .navigationTitle(site.name).navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Button("重新加载", systemImage: "arrow.clockwise") { revision += 1 }
            Menu {
                Toggle("本次预览允许运行脚本", isOn: $scripts)
            } label: { Label("网页设置", systemImage: "ellipsis.circle") }
        }
    }
}

private struct WebPanel: View {
    @StateObject private var reader: SiteReader
    init(node: Node, site: ProjectSite, scripts: Bool) {
        _reader = StateObject(wrappedValue: SiteReader(node: node, site: site, scripts: scripts))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button("上一页", systemImage: "chevron.left") { reader.webView?.goBack() }
                    .labelStyle(.iconOnly).disabled(!reader.back)
                Text("\(reader.site.project ?? "本机服务") · \(reader.site.port.formatted(.number.grouping(.never)))")
                    .lineLimit(1)
                Spacer()
                Label(reader.scripts ? "已启用脚本" : "只读预览", systemImage: "lock")
            }.font(.caption).foregroundStyle(.secondary).padding(.horizontal).padding(.vertical, 9)
            Divider()
            SiteSurface(reader: reader)
                .overlay {
                    if reader.failed {
                        ContentUnavailableView("无法打开这个页面", systemImage: "safari",
                            description: Text("请确认服务仍在运行。当前预览仅支持项目内的 GET 请求。"))
                            .background(.background)
                    } else if reader.loading { ProgressView() }
                }
        }
    }
}

struct ProjectSites: View {
    let device: Device
    var project: String? = nil
    @State private var sites: [ProjectSite] = []
    @State private var loading = true
    @State private var failure: String?

    var body: some View {
        List {
            if !sites.isEmpty {
                Section {
                    ForEach(sites) { site in
                        NavigationLink { SitePage(device: device, site: site) } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(site.name).font(.headline)
                                Text([site.project, String(site.port), site.discovered ? "项目发现" : "指定服务"]
                                    .compactMap { $0 }.joined(separator: " · "))
                                    .font(.caption).foregroundStyle(.secondary)
                            }.padding(.vertical, 4)
                        }
                    }
                } header: { Text(device.name) } footer: {
                    Text("仅预览授权服务。脚本默认关闭，预览不共享电脑或 Safari 的登录信息。")
                }
            }
        }
        .overlay {
            if loading { ProgressView() }
            else if sites.isEmpty {
                ContentUnavailableView("暂无可预览服务", systemImage: "safari",
                    description: Text(failure ?? "启动已授权项目的开发服务器后下拉刷新。"))
            }
        }
        .navigationTitle("网页预览").navigationBarTitleDisplayMode(.inline)
        .task { await refresh() }
        .refreshable { await refresh() }
    }

    private func refresh() async {
        defer { loading = false }
        do {
            sites = try await Node(device).sites().filter { project == nil || $0.project == project }
            failure = nil
        }
        catch { failure = WorkFailure.describe(error); sites = [] }
    }
}
