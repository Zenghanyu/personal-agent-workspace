import Foundation
import Combine

enum VoiceDraft {
    static let limit = 16_000

    static func merging(_ base: String, _ transcript: String) -> String? {
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let separator = base.isEmpty || base.last?.isNewline == true ? "" : "\n"
        let joined = base + separator + text
        return joined.unicodeScalars.count <= limit ? joined : nil
    }
}

enum VoiceIssue: Error {
    case microphone, speech, unavailable, audioInput, noWords, interrupted, unfinished

    var hint: String {
        switch self {
        case .microphone: "未获得麦克风权限。可以在系统设置中允许 Workspace 使用麦克风。"
        case .speech: "未获得语音识别权限。请在系统设置中检查 Workspace 的语音识别权限。"
        case .unavailable: "当前语言的设备端识别不可用。请切换语言或使用键盘。"
        case .audioInput: "麦克风暂时不可用。请检查音频设备或通话状态。"
        case .noWords: "没有听清，请再试一次。"
        case .interrupted: "录音已中断，请核对已识别的文字。"
        case .unfinished: "未取得最终转写，请核对已有文字或重新录音。"
        }
    }
}

enum VoiceEvent {
    case words(String, final: Bool)
    case failure(VoiceIssue)
}

@MainActor protocol VoiceSource: AnyObject {
    func authorize(locale: String) async throws
    func start(locale: String, receive: @escaping @MainActor (VoiceEvent) -> Void) throws
    func finish()
    func cancel()
}

@MainActor final class VoiceSession: ObservableObject {
    enum Stage { case ready, authorizing, listening, finishing, review }

    @Published private(set) var stage = Stage.ready
    @Published private(set) var text = ""
    @Published private(set) var issue: VoiceIssue?
    @Published private(set) var started = Date()
    private let source: VoiceSource
    private var generation = 0
    private var job: Task<Void, Never>?
    private let recordingLimit: Duration
    private let finalWait: Duration

    init(source: VoiceSource, recordingLimit: Duration = .seconds(60), finalWait: Duration = .seconds(3)) {
        self.source = source
        self.recordingLimit = recordingLimit
        self.finalWait = finalWait
    }

    func begin(locale: String) {
        guard stage == .ready || stage == .review else { return }
        discard()
        stage = .authorizing
        let id = generation
        let source = source
        job = Task { [weak self] in
            do {
                try await source.authorize(locale: locale)
                guard let self, id == self.generation, !Task.isCancelled else { return }
                self.stage = .listening
                self.started = Date()
                try source.start(locale: locale) { [weak self] event in
                    self?.accept(event, id: id)
                }
                if id == self.generation, self.stage == .listening {
                    self.deadline(after: self.recordingLimit, id: id)
                }
            } catch {
                self?.accept(.failure(error as? VoiceIssue ?? .audioInput), id: id)
            }
        }
    }

    private func deadline(after delay: Duration, id: Int) {
        job = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, id == self.generation else { return }
            if self.stage == .listening { self.stop() }
            else if self.stage == .finishing { self.review(.unfinished) }
        }
    }

    private func accept(_ event: VoiceEvent, id: Int) {
        guard id == generation else { return }
        switch event {
        case .words(let value, let final):
            let result = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !result.isEmpty { text = result }
            if final { review(result.isEmpty ? .unfinished : nil) }
        case .failure(let error):
            review(error)
        }
    }

    func stop() {
        guard stage == .listening else { return }
        job?.cancel()
        stage = .finishing
        deadline(after: finalWait, id: generation)
        source.finish()
    }

    func interrupt() {
        if stage == .listening || stage == .finishing { review(.interrupted) }
    }

    private func review(_ problem: VoiceIssue?) {
        release()
        if text.isEmpty && (problem == nil || problem == .unfinished) {
            issue = .noWords
        } else {
            issue = problem
        }
        stage = text.isEmpty ? .ready : .review
    }

    private func release() {
        // Invalidate callbacks before cancellation, including late permissions and final results.
        generation += 1
        job?.cancel()
        job = nil
        source.cancel()
    }

    func discard() {
        release()
        text = ""
        issue = nil
        stage = .ready
    }
}
