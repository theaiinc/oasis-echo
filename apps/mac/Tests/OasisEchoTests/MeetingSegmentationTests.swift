import AVFoundation
import XCTest
@testable import OasisEcho

final class SpeechSegmenterTests: XCTestCase {
    private let rate = 16_000

    private func tone(_ sec: Double, amp: Float = 0.2) -> [Float] {
        (0..<Int(sec * Double(rate))).map { i in amp * sin(Float(i) * 0.05) }
    }

    private func silence(_ sec: Double) -> [Float] {
        [Float](repeating: 0, count: Int(sec * Double(rate)))
    }

    func testCutsSegmentsAtPauses() {
        let seg = SpeechSegmenter()
        var out: [SpeechSegment] = []
        out += seg.append(silence(0.5))
        out += seg.append(tone(1.0))
        out += seg.append(silence(1.0))
        out += seg.append(tone(0.8))
        out += seg.append(silence(1.0))
        XCTAssertEqual(out.count, 2)
        // First segment starts at speech onset minus the 200 ms pre-roll.
        XCTAssertEqual(Double(out[0].startSample) / Double(rate), 0.3, accuracy: 0.03)
        XCTAssertEqual(Double(out[1].startSample) / Double(rate), 2.3, accuracy: 0.03)
        XCTAssertNil(seg.flush())
    }

    func testIgnoresBlipsShorterThanMinimumSpeech() {
        let seg = SpeechSegmenter()
        var out = seg.append(tone(0.1))
        out += seg.append(silence(1.0))
        XCTAssertTrue(out.isEmpty)
    }

    func testForcesCutOnLongMonologue() {
        let seg = SpeechSegmenter(maxSegmentSec: 5)
        let out = seg.append(tone(12))
        XCTAssertEqual(out.count, 2)
        XCTAssertNotNil(seg.flush())
    }

    func testFlushEmitsOpenSpeechAcrossSmallAppends() {
        let seg = SpeechSegmenter()
        let audio = tone(1.0)
        var out: [SpeechSegment] = []
        // Feed in odd-sized chunks, like hardware buffers after resampling.
        var i = 0
        while i < audio.count {
            let end = min(audio.count, i + 341)
            out += seg.append(Array(audio[i..<end]))
            i = end
        }
        XCTAssertTrue(out.isEmpty)
        let last = seg.flush()
        XCTAssertNotNil(last)
        XCTAssertGreaterThan(last!.samples.count, rate * 9 / 10)
    }
}

final class MeetingEchoFilterTests: XCTestCase {
    func testDropsMicRehearingOfRemoteSpeech() {
        XCTAssertTrue(MeetingEchoFilter.isEcho(
            mic: "so the quarterly numbers look pretty good",
            remote: ["So the quarterly numbers look pretty good overall, thanks."]
        ))
    }

    func testKeepsGenuineReply() {
        XCTAssertFalse(MeetingEchoFilter.isEcho(
            mic: "I think we should ship it on Friday instead",
            remote: ["So the quarterly numbers look pretty good overall."]
        ))
    }

    func testShortRepliesNeedExactRemoteMatch() {
        XCTAssertFalse(MeetingEchoFilter.isEcho(
            mic: "yeah",
            remote: ["yeah so the plan is to ship next week"]
        ))
        XCTAssertTrue(MeetingEchoFilter.isEcho(mic: "Yeah.", remote: ["yeah"]))
    }

    func testNoRemoteMeansNoEcho() {
        XCTAssertFalse(MeetingEchoFilter.isEcho(mic: "hello there everyone", remote: []))
    }
}

final class MeetingRecoveryTests: XCTestCase {
    func testParsesRecordingNames() {
        XCTAssertEqual(MeetingRecovery.parse("meeting-1787401371291.caf")?.startedAt, 1_787_401_371_291)
        XCTAssertEqual(MeetingRecovery.parse("meeting-1787401371291.caf")?.isCallAudio, false)
        XCTAssertEqual(MeetingRecovery.parse("meeting-1787401371291.call.caf")?.isCallAudio, true)
        let resume = MeetingRecovery.parse("meeting-1787401371291-resume-1787401431291.caf")
        XCTAssertEqual(resume?.startedAt, 1_787_401_371_291)
        XCTAssertEqual(resume?.offsetSec, 60)
        XCTAssertNil(MeetingRecovery.parse("notes.caf"))
        XCTAssertNil(MeetingRecovery.parse("meeting-abc.caf"))
    }

    func testSegmentsADecodedRecording() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("meeting-test-\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            // 0.5 s silence, 1 s tone, 1 s silence, 1 s tone, 1 s silence.
            for (sec, amp) in [(0.5, Float(0)), (1, 0.2), (1, 0), (1, 0.2), (1, 0)] {
                let n = AVAudioFrameCount(sec * 48_000)
                let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: n)!
                buf.frameLength = n
                for i in 0..<Int(n) { buf.floatChannelData![0][i] = amp * sin(Float(i) * 0.05) }
                try file.write(from: buf)
            }
        }
        let segments = try await MeetingRecovery.segments(of: .init(url: url, isCallAudio: false, offsetSec: 0))
        XCTAssertEqual(segments.count, 2)
        XCTAssertEqual(Double(segments[1].startSample) / 16_000, 2.3, accuracy: 0.05)
    }

    @MainActor
    func testMergeChannelsOrdersAndDropsEchoes() {
        let merged = MeetingController.mergeChannels([
            MeetingSegment(elapsedSec: 12, speaker: "You", text: "so the quarterly numbers look pretty good"),
            MeetingSegment(elapsedSec: 30, speaker: "You", text: "I think we should ship on Friday"),
            MeetingSegment(elapsedSec: 10, speaker: "Others", text: "So the quarterly numbers look pretty good overall."),
        ])
        XCTAssertEqual(merged.map(\.elapsedSec), [10, 30])
        XCTAssertEqual(merged.map(\.speaker), ["Others", "You"])
    }
}

@MainActor
final class RecoveryQueueTests: XCTestCase {
    func testQueueDeduplicatesAndCancels() {
        let controller = MeetingController(state: AppState())
        controller.enqueueRecovery(startedAt: 1, kind: .retranscribe)
        controller.enqueueRecovery(startedAt: 1, kind: .retranscribe)
        controller.enqueueRecovery(startedAt: 2, kind: .regenerateNotes)
        XCTAssertEqual(controller.recoveryJobs.map(\.id), [1, 2])
        XCTAssertTrue(controller.recoveryJobs.allSatisfy(\.isActive))

        controller.cancelRecovery(startedAt: 2)
        XCTAssertEqual(controller.recoveryJobs.map(\.id), [1])
        controller.cancelRecovery(startedAt: 1)
        XCTAssertTrue(controller.recoveryJobs.isEmpty)
    }
}
