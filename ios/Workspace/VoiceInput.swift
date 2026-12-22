import AVFoundation
import SwiftUI

struct VoiceButton: View {
    @Binding var draft: String
    let enabled: Bool
    var identifier: String = "voiceInput"
    let unfocus: () -> Void
    @State private var showing = false

    var body: some View {
        Button {
            unfocus()
            showing = true
        } label: {
            Image(systemName: "mic.fill").font(.title3)
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .disabled(!enabled)
        .accessibilityLabel("语音输入")
        .accessibilityIdentifier(identifier)
        .onChange(of: enabled) { if !enabled { showing = false } }
        .onDisappear { showing = false }
        .sheet(isPresented: $showing) {
            VoiceInput(draft: $draft)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
    }
}

private struct VoiceInput: View {
    @Binding var draft: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @AppStorage("workspace.voiceLocale") private var locale = "zh-CN"
    @StateObject private var session = VoiceSession(source: source())

    @MainActor private static func source() -> VoiceSource {
        #if DEBUG && targetEnvironment(simulator)
        let env = ProcessInfo.processInfo.environment
        if env["SIMULATOR_DEVICE_NAME"] == "Workspace Voice QA", let sample = env["PAW_VOICE_FIXTURE"] {
            return SimulatedSpeech(sample: sample)
        }
        #endif
        return PhoneSpeech()
    }

    private var merged: String? { VoiceDraft.merging(draft, session.text) }
    private var listening: Bool { session.stage == .listening }

    var body: some View {
        NavigationStack {
            VStack(spacing: 14) {
                Picker("识别语言", selection: $locale) {
                    Text("普通话").tag("zh-CN")
                    Text("英语").tag("en-US")
                }.pickerStyle(.segmented)
                    .disabled(session.stage != .ready && session.stage != .review)
                    .onChange(of: locale) {
                        if session.stage == .ready { session.discard() }
                    }
                transcript
                controls
            }
            .padding(.horizontal, 20).padding(.top, 10).padding(.bottom, 16)
            .navigationTitle("语音输入").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { cancel() }.accessibilityIdentifier("cancelVoice")
                }
            }
        }
        .onDisappear { session.discard() }
        .onChange(of: phase) {
            if phase == .background { cancel() }
            else if phase == .inactive { session.interrupt() }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { event in
            if event.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue {
                session.interrupt()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { event in
            if event.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
                session.interrupt()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.mediaServicesWereResetNotification)) { _ in
            session.interrupt()
        }
    }

    private var transcript: some View {
        ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if listening {
                        HStack {
                            Image(systemName: "waveform").symbolEffect(.variableColor.iterative)
                            Text("正在听")
                            Spacer()
                            Text(session.started, style: .timer).monospacedDigit()
                        }.foregroundStyle(.indigo).font(.subheadline.weight(.medium))
                    }
                    if !session.text.isEmpty {
                        Text(verbatim: session.text).font(.body).lineSpacing(4)
                            .accessibilityIdentifier("voiceTranscript")
                    } else if session.issue == nil {
                        Text(listening ? "请说出想发给助手的内容…" : "每次最多 60 秒，仅在本机转写。核对后可加入草稿，不会自动发送。")
                            .foregroundStyle(.secondary)
                    }
                    if let issue = session.issue {
                        Label(issue.hint, systemImage: "exclamationmark.circle")
                            .foregroundStyle(.secondary).font(.callout).accessibilityIdentifier("voiceIssue")
                    }
                    if !session.text.isEmpty && merged == nil {
                        Text("加上这段话将超过 16,000 字符，请缩短草稿或重新录音。")
                            .foregroundStyle(.orange).font(.callout)
                    }
                    Color.clear.frame(height: 1).id("last")
                }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
            }
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 18))
            .onChange(of: session.text) { reader.scrollTo("last") }
        }
    }

    private var controls: some View {
        HStack(spacing: 14) {
            switch session.stage {
            case .ready:
                Button { session.begin(locale: locale) } label: {
                    Label("开始说话", systemImage: "mic.fill").frame(maxWidth: .infinity)
                }.accessibilityIdentifier("startVoice")
            case .authorizing, .finishing:
                ProgressView(session.stage == .authorizing ? "检查权限…" : "正在转写…")
                    .frame(maxWidth: .infinity)
            case .listening:
                Button { session.stop() } label: {
                    Label("停止录音", systemImage: "stop.fill").frame(maxWidth: .infinity)
                }.accessibilityIdentifier("stopVoice")
            case .review:
                Button("重录") { session.begin(locale: locale) }
                    .buttonStyle(.bordered).accessibilityIdentifier("retryVoice")
                Button {
                    guard let merged, phase == .active else { return }
                    draft = merged
                    cancel()
                } label: {
                    Label("加入草稿", systemImage: "text.append").frame(maxWidth: .infinity)
                }.disabled(merged == nil).accessibilityIdentifier("insertVoice")
            }
        }
        .buttonStyle(.borderedProminent).controlSize(.large)
    }

    private func cancel() {
        session.discard()
        dismiss()
    }
}

#if DEBUG && targetEnvironment(simulator)
@MainActor private final class SimulatedSpeech: VoiceSource {
    let sample: String
    var receive: ((VoiceEvent) -> Void)?
    init(sample: String) { self.sample = sample }
    func authorize(locale: String) async throws {
        if sample == "denied" { throw VoiceIssue.microphone }
    }
    func start(locale: String, receive: @escaping @MainActor (VoiceEvent) -> Void) {
        self.receive = receive
        receive(.words("测试", final: false))
    }
    func finish() { receive?(.words("测试语音草稿", final: true)) }
    func cancel() { receive = nil }
}
#endif
