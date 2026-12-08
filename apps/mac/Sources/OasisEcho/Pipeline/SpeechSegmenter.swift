import Foundation

/// A span of speech cut out of a continuous 16 kHz mono stream.
struct SpeechSegment: Equatable {
    /// Samples including a short pre-roll before speech onset.
    let samples: [Float]
    /// Offset of `samples[0]` from the start of the stream, in samples.
    let startSample: Int
}

/// Energy-based voice-activity segmenter for meeting capture. Cuts a
/// continuous stream into utterance-sized clips at natural pauses so each
/// clip can be transcribed independently (see POST /stt/clip), instead of
/// holding one rolling buffer for the whole meeting.
///
/// Not thread-safe: feed it from one serial queue.
final class SpeechSegmenter {
    let sampleRate: Int
    private let frameSize: Int
    private let minThreshold: Float
    private let hangoverFrames: Int
    private let minSpeechFrames: Int
    private let maxSegmentFrames: Int
    private let prerollFrames: Int

    private var pending: [Float] = []
    private var consumed = 0
    private var noiseFloor: Float = 0
    private var preroll: [[Float]] = []
    private var current: [Float] = []
    private var currentStart = 0
    private var speechFrames = 0
    private var silentRun = 0
    private var inSpeech = false

    /// - Parameters:
    ///   - minThreshold: RMS floor for a frame to count as speech. The
    ///     effective threshold also tracks 3× the running noise floor.
    ///   - pauseSec: silence that ends a segment.
    ///   - maxSegmentSec: hard cut so a monologue still transcribes in pieces.
    init(
        sampleRate: Int = 16_000,
        minThreshold: Float = 0.01,
        pauseSec: Double = 0.7,
        minSpeechSec: Double = 0.25,
        maxSegmentSec: Double = 20,
        prerollSec: Double = 0.2
    ) {
        self.sampleRate = sampleRate
        self.frameSize = sampleRate / 50 // 20 ms
        self.minThreshold = minThreshold
        let fps = Double(sampleRate) / Double(sampleRate / 50)
        self.hangoverFrames = max(1, Int(pauseSec * fps))
        self.minSpeechFrames = max(1, Int(minSpeechSec * fps))
        self.maxSegmentFrames = max(1, Int(maxSegmentSec * fps))
        self.prerollFrames = max(0, Int(prerollSec * fps))
    }

    /// Feed more samples; returns any segments completed by them.
    func append(_ samples: [Float]) -> [SpeechSegment] {
        pending.append(contentsOf: samples)
        var out: [SpeechSegment] = []
        var offset = 0
        while pending.count - offset >= frameSize {
            let frame = Array(pending[offset..<(offset + frameSize)])
            offset += frameSize
            if let seg = process(frame: frame, at: consumed) { out.append(seg) }
            consumed += frameSize
        }
        pending.removeFirst(offset)
        return out
    }

    /// End of stream: emit whatever speech is still open.
    func flush() -> SpeechSegment? {
        guard inSpeech else { return nil }
        return closeSegment()
    }

    private func process(frame: [Float], at position: Int) -> SpeechSegment? {
        let level = Self.rms(frame)
        let threshold = max(minThreshold, noiseFloor * 3)
        let isSpeech = level >= threshold
        if !isSpeech {
            // Track the floor from non-speech frames only, so a long
            // stretch of talking doesn't raise the bar for itself.
            noiseFloor = noiseFloor == 0 ? level : noiseFloor * 0.95 + level * 0.05
        }

        if !inSpeech {
            if isSpeech {
                inSpeech = true
                currentStart = position - preroll.count * frameSize
                current = preroll.flatMap { $0 } + frame
                preroll.removeAll()
                speechFrames = 1
                silentRun = 0
            } else {
                preroll.append(frame)
                if preroll.count > prerollFrames { preroll.removeFirst() }
            }
            return nil
        }

        current.append(contentsOf: frame)
        if isSpeech {
            speechFrames += 1
            silentRun = 0
        } else {
            silentRun += 1
        }
        if silentRun >= hangoverFrames || current.count >= maxSegmentFrames * frameSize {
            return closeSegment()
        }
        return nil
    }

    private func closeSegment() -> SpeechSegment? {
        defer {
            inSpeech = false
            current = []
            speechFrames = 0
            silentRun = 0
        }
        guard speechFrames >= minSpeechFrames else { return nil }
        // Drop most of the trailing silence; keep a little for the tail.
        let trailingKeep = min(silentRun, prerollFrames) * frameSize
        let trim = silentRun * frameSize - trailingKeep
        let samples = trim > 0 ? Array(current.dropLast(trim)) : current
        return SpeechSegment(samples: samples, startSample: max(0, currentStart))
    }

    private static func rms(_ frame: [Float]) -> Float {
        guard !frame.isEmpty else { return 0 }
        var sum: Float = 0
        for s in frame { sum += s * s }
        return sqrt(sum / Float(frame.count))
    }
}
