import SwiftUI

struct ScreenPage: View {
    let device: Device
    @Environment(\.scenePhase) private var phase
    @StateObject private var assistant = DesktopConnection()
    @State private var index: ScreenIndex?
    @State private var failure: String?

    var body: some View {
        List {
            if let result = assistant.result, result.requiresCheck {
                Section("请检查上次 Skydive 协助") {
                    Text(result.summary).foregroundStyle(.orange).font(.callout)
                    Button("再次核实退出") { Task { await assistant.reconcile(device) } }
                    Button("我已在 Mac 上核对") { assistant.clear() }
                }
            }
            if let failure {
                Text(failure).foregroundStyle(.secondary)
                Button("重试") { Task { await refresh() } }
            } else if let index {
                if !index.permitted {
                    if device.platform == "Windows" {
                        ContentUnavailableView("Windows 桌面不可用", systemImage: "lock.display",
                            description: Text("请解锁电脑，并在已登录的桌面中运行 Workspace 节点。"))
                    } else {
                        ContentUnavailableView("需要在 Mac 上授权", systemImage: "lock.display",
                            description: Text("请在 Mac 上运行 WorkspaceCapture request，并允许屏幕录制。手机不能代为授权。"))
                    }
                    Button("重新检查") { Task { await refresh() } }
                } else if index.displays.isEmpty {
                    Text("没有可用显示器").foregroundStyle(.secondary)
                } else {
                    Section {
                        ForEach(Array(index.displays.enumerated()), id: \.element.id) { number, item in
                            NavigationLink {
                                Viewer(device: device, display: item, assistant: assistant)
                            } label: {
                                HStack(spacing: 14) {
                                    Image(systemName: "display").foregroundStyle(.tint).font(.title2)
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(item.primary ? "主显示器" : "显示器 \(number + 1)").font(.headline)
                                        Text("\(item.width) × \(item.height)").font(.subheadline).foregroundStyle(.secondary)
                                    }
                                }.padding(.vertical, 6)
                            }
                        }
                    } header: { Text(device.name) } footer: {
                        Text("选择一台显示器开始只读观看。仅传输画面。离开页面或将 App 切到后台时会断开。")
                    }
                }
            } else { ProgressView("正在读取显示器…") }
        }
        .navigationTitle("实时屏幕").navigationBarTitleDisplayMode(.inline)
        .task { await refresh() }
        .task(id: phase) { if phase == .active { await assistant.reconcile(device) } }
        .refreshable { await refresh() }
    }

    @MainActor private func refresh() async {
        failure = nil
        do { index = try await Node(device).screens() }
        catch { if !Task.isCancelled { failure = error.localizedDescription } }
    }
}

private struct Viewer: View {
    let device: Device
    let display: ScreenIndex.Display
    @StateObject private var feed = ScreenFeed()
    @ObservedObject var assistant: DesktopConnection
    @State private var showingAssistant = false
    @State private var approved: DesktopRequest?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @AppStorage("screenProfile") private var profile: ScreenProfile = .balanced
    @State private var revision = 0
    @State private var expanded = false
    @State private var suspended = false

    private var canAssist: Bool {
        device.role == "primary" && Set(device.grants).isSuperset(of: ["screen","skydive"])
            && phase == .active && !suspended && feed.frame != nil && feed.errorMessage == nil
            && assistant.result?.requiresCheck != true
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if phase != .active || suspended {
                Button("重新开始观看", systemImage: "play.circle") {
                    suspended = false
                    revision += 1
                }.buttonStyle(.bordered)
            } else if let message = feed.errorMessage {
                VStack(spacing: 20) {
                    Text(message).multilineTextAlignment(.center).font(.callout)
                    Button("重连", systemImage: "arrow.clockwise") { revision += 1 }.buttonStyle(.bordered)
                }.padding(30)
            } else if let image = feed.frame {
                ZoomFrame(image: image)
                    .accessibilityLabel("来自 \(device.name) 的只读屏幕。可双击或双指缩放。")
            } else {
                ProgressView(device.platform == "Windows" ? "请在 Windows 电脑上允许本次观看" : "正在连接显示器…")
                    .tint(.white)
            }
        }
        .safeAreaInset(edge: .top) {
            if !expanded {
                HStack {
                    Image(systemName: "eye").foregroundStyle(.white.opacity(0.7))
                    Text(device.name).font(.headline).lineLimit(1)
                    Spacer()
                    if assistant.running {
                        Label("Skydive 协助中", systemImage: "hand.raised.fill").foregroundStyle(.orange).font(.caption)
                    } else if canAssist {
                        Button("Skydive", systemImage: "cursorarrow.click") { showingAssistant = true }
                            .accessibilityIdentifier("openDesktopHelper")
                    } else { Label("只读", systemImage: "lock.fill").font(.caption) }
                }.padding(.horizontal).padding(.vertical, 10).background(.black)
            }
        }
        .safeAreaInset(edge: .bottom) {
            if assistant.running {
                DesktopLiveBar(link: assistant)
            } else if !expanded {
                if let result = assistant.result {
                    DesktopResultView(event: result, check: {
                        Task { await assistant.reconcile(device) }
                    }, clear: { assistant.clear() })
                }
                HStack(spacing: 18) {
                    Menu {
                        Picker("画质", selection: $profile) {
                            ForEach(ScreenProfile.allCases, id: \.self) { item in Text(item.title).tag(item) }
                        }
                    } label: { Label(profile.title, systemImage: "slider.horizontal.3") }
                    Spacer()
                    Button("全屏", systemImage: "arrow.up.left.and.arrow.down.right") { expanded = true }
                        .labelStyle(.iconOnly)
                    Button("结束观看") { feed.stop(); dismiss() }
                        .buttonStyle(.borderedProminent).tint(.red)
                }.padding().background(.black)
            }
        }
        .overlay(alignment: .topTrailing) {
            if expanded {
                Button("退出全屏", systemImage: "arrow.down.right.and.arrow.up.left") { expanded = false }
                    .font(.title3).labelStyle(.iconOnly).padding(14)
                    .background(.black.opacity(0.68), in: Circle()).padding()
            }
        }
        .foregroundStyle(.white)
        .tint(.white)
        .toolbar(.hidden, for: .tabBar, .navigationBar)
        .statusBarHidden(expanded)
        .sheet(isPresented: $showingAssistant, onDismiss: {
            if let approved, canAssist { assistant.start(approved, device: device) }
            approved = nil
        }) {
            DesktopComposer(device: device) { request in approved = request }
        }
        .onChange(of: phase) {
            if phase != .active { suspended = true; expanded = false; stopViewing() }
        }
        .onChange(of: canAssist) { if !canAssist { assistant.disconnect(); approved = nil; showingAssistant = false } }
        .onChange(of: profile) { feed.stop(); revision += 1 }
        .task(id: phase == .active && !assistant.running) {
            if phase == .active && !assistant.running { await assistant.reconcile(device) }
        }
        .task(id: revision) {
            guard !suspended && phase == .active else { return }
            if revision > 0 { try? await Task.sleep(for: .milliseconds(400)) }
            guard !Task.isCancelled, !suspended else { return }
            await feed.watch(display, device: device, profile: profile)
        }
        .onDisappear { stopViewing() }
    }

    private func stopViewing() {
        approved = nil
        showingAssistant = false
        assistant.disconnect()
        feed.stop()
    }
}

private struct ZoomFrame: UIViewRepresentable {
    let image: UIImage
    func makeUIView(context: Context) -> FrameScrollView { FrameScrollView() }
    func updateUIView(_ view: FrameScrollView, context: Context) { view.display(image) }
}

private final class FrameScrollView: UIScrollView, UIScrollViewDelegate {
    private let picture = UIImageView()
    private var viewport = CGSize.zero
    private var dimensions = CGSize.zero

    init() {
        super.init(frame: .zero)
        delegate = self
        showsVerticalScrollIndicator = false
        showsHorizontalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        maximumZoomScale = 6
        addSubview(picture)
        let gesture = UITapGestureRecognizer(target: self, action: #selector(doubleTap(_:)))
        gesture.numberOfTapsRequired = 2
        addGestureRecognizer(gesture)
    }

    required init?(coder: NSCoder) { nil }

    func display(_ image: UIImage) {
        picture.image = image
        if dimensions != image.size {
            dimensions = image.size
            viewport = .zero
            setNeedsLayout()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard viewport != bounds.size, bounds.width > 0, bounds.height > 0, dimensions.width > 0 else { return }
        viewport = bounds.size
        zoomScale = 1
        let fit = min(viewport.width / dimensions.width, viewport.height / dimensions.height)
        picture.frame = CGRect(x: 0, y: 0, width: dimensions.width * fit, height: dimensions.height * fit)
        contentSize = picture.frame.size
        centerFrame()
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { picture }
    func scrollViewDidZoom(_ scrollView: UIScrollView) { centerFrame() }
    private func centerFrame() {
        let x = max(0, (bounds.width - picture.frame.width) / 2)
        let y = max(0, (bounds.height - picture.frame.height) / 2)
        contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
    }

    @objc private func doubleTap(_ gesture: UITapGestureRecognizer) {
        if zoomScale > 1.1 { setZoomScale(1, animated: true); return }
        let point = gesture.location(in: picture)
        let rect = CGRect(x: point.x - bounds.width / 6, y: point.y - bounds.height / 6,
                          width: bounds.width / 3, height: bounds.height / 3)
        zoom(to: rect, animated: true)
    }
}
