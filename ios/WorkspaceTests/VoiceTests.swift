import XCTest
@testable import Workspace

@MainActor private final class StubVoice: VoiceSource {
    var permissionError: VoiceIssue?
    var startError: VoiceIssue?
    var permission: CheckedContinuation<Void, Never>?
    var waitForPermission = false
    var locale: String?
    var starts = 0
    var stops = 0
    var capturing = false
    var receive: (@MainActor (VoiceEvent) -> Void)?

    func authorize(locale: String) async throws {
        self.locale = locale
        if waitForPermission { await withCheckedContinuation { permission = $0 } }
        if let permissionError { throw permissionError }
    }

    func start(locale: String, receive: @escaping @MainActor (VoiceEvent) -> Void) throws {
        XCTAssertEqual(locale, self.locale)
        starts += 1
        capturing = true
        if let startError { throw startError }
        self.receive = receive
    }

    func finish() { stops += 1; capturing = false }
    func cancel() { capturing = false; receive = nil }
}

final class VoiceTests: XCTestCase {
    func testMergePreservesTypingAndDropsEmptySpeech() {
        XCTAssertEqual(VoiceDraft.merging("  base  ", "\n\tnote \n"), "  base  \nnote")
        XCTAssertNil(VoiceDraft.merging("base", ""))
        XCTAssertNil(VoiceDraft.merging("base", " \n\t "))
        XCTAssertEqual(VoiceDraft.merging("base\n", "说话"), "base\n说话")
        XCTAssertEqual(VoiceDraft.merging("", "说话"), "说话")
        XCTAssertEqual(VoiceDraft.merging("base\r\n", "note"), "base\r\nnote")
    }

    func testLimitCountsUnicodeScalarsIncludingTheSeparator() {
        let words = "👍🏽e\u{0301}" + String(repeating: "a", count: 15_994)
        let merged = VoiceDraft.merging("b", words)
        XCTAssertEqual(merged, "b\n" + words)
        XCTAssertEqual(merged?.unicodeScalars.count, 16_000)
        XCTAssertNil(VoiceDraft.merging("b", words + "!"))
    }

    @MainActor private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Voice session did not reach the expected state")
    }

    @MainActor func testDuplicateTapsFinalAndLateResults() async throws {
        let input = StubVoice()
        let session = VoiceSession(source: input)
        session.begin(locale: "en-US")
        session.begin(locale: "zh-CN")
        try await waitUntil { session.stage == .listening }
        XCTAssertEqual(input.starts, 1)
        XCTAssertEqual(input.locale, "en-US")
        let stale = try XCTUnwrap(input.receive)
        stale(.words("hel", final: false))
        session.stop()
        session.stop()
        XCTAssertFalse(input.capturing)
        XCTAssertEqual(input.stops, 1)
        XCTAssertEqual(session.stage, .finishing)
        stale(.words("hello", final: true))
        XCTAssertEqual(session.stage, .review)
        XCTAssertEqual(session.text, "hello")
        session.begin(locale: "zh-CN")
        try await waitUntil { session.stage == .listening }
        stale(.words("wrong", final: true))
        XCTAssertTrue(session.text.isEmpty)
        input.receive?(.words("第二次", final: true))
        XCTAssertEqual(session.text, "第二次")
        XCTAssertFalse(input.capturing)
        session.discard()
        XCTAssertTrue(session.text.isEmpty)
    }

    @MainActor func testDeniedOrUnavailableNeverOpensInput() async throws {
        for reason in [VoiceIssue.microphone, .speech, .unavailable] {
            let input = StubVoice()
            input.permissionError = reason
            let session = VoiceSession(source: input)
            session.begin(locale: "zh-CN")
            try await waitUntil { session.stage == .ready }
            XCTAssertEqual(session.issue, reason)
            XCTAssertEqual(input.starts, 0)
        }
    }

    @MainActor func testCancellingAnOutstandingPermissionDoesNotStartRecording() async throws {
        let input = StubVoice()
        input.waitForPermission = true
        let session = VoiceSession(source: input)
        session.begin(locale: "zh-CN")
        try await waitUntil { input.permission != nil }
        session.discard()
        input.permission?.resume()
        input.permission = nil
        await Task.yield()
        XCTAssertEqual(session.stage, .ready)
        XCTAssertEqual(input.starts, 0)
    }

    @MainActor func testFailedStartAndInterruptionReleaseMicrophone() async throws {
        let input = StubVoice()
        let session = VoiceSession(source: input)
        input.startError = .audioInput
        session.begin(locale: "en-US")
        try await waitUntil { session.issue != nil }
        XCTAssertFalse(input.capturing)
        input.startError = nil
        session.begin(locale: "en-US")
        try await waitUntil { input.capturing }
        let stale = try XCTUnwrap(input.receive)
        stale(.words("partial", final: false))
        session.interrupt()
        stale(.words("late", final: true))
        XCTAssertEqual(session.issue, .interrupted)
        XCTAssertEqual(session.stage, .review)
        XCTAssertEqual(session.text, "partial")
        XCTAssertFalse(input.capturing)
    }

    @MainActor func testDeadlineAndMissingFinalLeaveOnlyReviewableText() async throws {
        let input = StubVoice()
        let session = VoiceSession(source: input, recordingLimit: .milliseconds(80), finalWait: .milliseconds(20))
        session.begin(locale: "zh-CN")
        try await waitUntil { input.capturing }
        input.receive?(.words("第一段", final: false))
        try await waitUntil { session.stage == .review }
        XCTAssertEqual(input.stops, 1)
        XCTAssertFalse(input.capturing)
        XCTAssertEqual(session.text, "第一段")
        XCTAssertEqual(session.issue, .unfinished)
    }

    @MainActor func testEmptyRecognitionCannotReplaceExistingDraft() async throws {
        let input = StubVoice()
        let session = VoiceSession(source: input)
        session.begin(locale: "en-US")
        try await waitUntil { input.capturing }
        input.receive?(.words("  ", final: true))
        XCTAssertEqual(session.stage, .ready)
        XCTAssertEqual(session.issue, .noWords)
        XCTAssertFalse(input.capturing)
        XCTAssertNil(VoiceDraft.merging("keep", session.text))
    }
}
