import AVFoundation
import Speech
import UIKit

@MainActor final class PhoneSpeech: VoiceSource {
    private var engine: AVAudioEngine?
    private var recognizer: SFSpeechRecognizer?
    private var audio: SFSpeechAudioBufferRecognitionRequest?
    private var recognition: SFSpeechRecognitionTask?
    private var previous: (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)?

    func authorize(locale: String) async throws {
        guard SFSpeechRecognizer(locale: Locale(identifier: locale))?.supportsOnDeviceRecognition == true
        else { throw VoiceIssue.unavailable }
        let authorization = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        try Task.checkCancellation()
        guard authorization == .authorized else { throw VoiceIssue.speech }
        guard await AVAudioApplication.requestRecordPermission() else { throw VoiceIssue.microphone }
        try Task.checkCancellation()
        // System permission dialogs can leave the app inactive for a short time.
        for _ in 0..<15 where UIApplication.shared.applicationState == .inactive {
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    func start(locale: String, receive: @escaping @MainActor (VoiceEvent) -> Void) throws {
        guard UIApplication.shared.applicationState == .active else { throw VoiceIssue.interrupted }
        guard let local = SFSpeechRecognizer(locale: Locale(identifier: locale)),
              local.isAvailable, local.supportsOnDeviceRecognition else { throw VoiceIssue.unavailable }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.contextualStrings = ["Codex", "Claude Code", "OMP", "OpenClaw", "DeepSeek", "VPS", "Workspace"]
        let session = AVAudioSession.sharedInstance()
        let prior = (session.category, session.mode, session.categoryOptions)
        try session.setCategory(.record, mode: .measurement)
        previous = prior
        try session.setActive(true)
        let input = AVAudioEngine()
        let node = input.inputNode
        let format = node.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0, session.isInputAvailable
        else { throw VoiceIssue.audioInput }

        engine = input
        recognizer = local
        audio = request
        Self.installTap(on: node, format: format, request: request)
        recognition = local.recognitionTask(with: request) { result, error in
            let words = result?.bestTranscription.formattedString
            let final = result?.isFinal == true
            Task { @MainActor in
                if let words { receive(.words(words, final: final)) }
                if error != nil && !final { receive(.failure(.unfinished)) }
            }
        }
        input.prepare()
        try input.start()
    }

    // The audio tap runs on an audio thread. It must not touch view state.
    private nonisolated static func installTap(on node: AVAudioInputNode, format: AVAudioFormat,
                                              request: SFSpeechAudioBufferRecognitionRequest) {
        node.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
        }
    }

    func finish() {
        if let engine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
            self.engine = nil
            audio?.endAudio()
        }
        if let previous {
            let session = AVAudioSession.sharedInstance()
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            try? session.setCategory(previous.0, mode: previous.1, options: previous.2)
            self.previous = nil
        }
    }

    func cancel() {
        finish()
        recognition?.cancel()
        recognition = nil
        recognizer = nil
        audio = nil
    }
}
