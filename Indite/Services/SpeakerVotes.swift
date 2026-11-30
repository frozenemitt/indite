import CoreML
import FluidAudio
import os

/// Settles the words the speaker turns leave in doubt by comparing voiceprints.
///
/// The turns say who was talking when, and a word goes to the turn under it. Two kinds
/// of word were credited wrongly that way:
/// - A word under two people's turns at once. The shorter turn won, which is right for
///   a "yeah" cut in under someone's sentence and wrong when the short turn is a
///   spurious flicker laid over the person really talking ("into the" at 11:45 of a
///   test call went to someone who said nothing).
/// - The words either side of a handover. The turns change a word or two away from
///   where the voice does, so the first word of a reply stayed with the person before.
///
/// For each such word, a voiceprint of its own audio is compared with each candidate's
/// average voiceprint, and the closer one takes it. Measured on three benchmarks with
/// known speakers (a call's two channels mixed into one, and two conversations spliced
/// from stretches of one voice): words wrong fell from 229, 38 and 21 with one speaker
/// at a time to 176, 31 and 11; near handovers, from 199, 21 and 17 to 158, 13 and 9.
/// Moving handovers onto the nearest pause instead made all three worse, and so did
/// asking the on-device language model.
///
/// The voiceprint is computed as FluidAudio's own re-embedding does: the span repeated
/// to fill the model's 10-second window, its filterbank, then the embedding model with
/// every frame weighted.
struct SpeakerVotes {

    /// Audio either side of a word, so a short word carries enough voice to judge.
    static let padding: TimeInterval = 0.15
    /// How much closer one voice must be before a word at a handover changes hands.
    /// A word under two turns needs no margin: one of them has to have it.
    static let handoverMargin: Float = 0.1
    /// Turns long enough, and alone enough, to stand for a voice.
    static let centroidTurnSeconds: TimeInterval = 2
    static let centroidTurnsPerSpeaker = 40

    let fbankModel: MLModel
    let embeddingModel: MLModel
    /// The track's audio at 16 kHz between two moments, in seconds.
    let read: (TimeInterval, TimeInterval) -> [Float]

    private static let log = Logger(subsystem: "com.indite.app", category: "Diarization")

    /// A speaker for each of `words`, in the order given.
    func labels(for words: [TimedTranscriptSegment], turns: [SpeakerTurn]) -> [String] {
        let sorted = turns.sorted { $0.start < $1.start }
        var labels = words.map { SpeakerAlignment.speakerId(at: $0.midpoint, in: sorted) }
        guard words.count > 1, Set(turns.map(\.speakerId)).count > 1 else { return labels }

        do {
            let started = Date()
            let centroids = try voices(of: turns)
            var embedded: [Int: [Float]] = [:]
            func print(_ index: Int) throws -> [Float]? {
                if let known = embedded[index] { return known }
                let word = words[index]
                let found = try embedding(from: word.start - Self.padding, to: word.end + Self.padding)
                embedded[index] = found
                return found
            }

            // Words under two people's turns go to the closer voice.
            var overlapped = 0
            for index in words.indices {
                let time = words[index].midpoint
                let candidates = Set(turns.filter { $0.covers(time) }.map(\.speakerId)).filter { centroids[$0] != nil }
                guard candidates.count > 1, let voice = try print(index) else { continue }
                labels[index] = candidates.max { similarity(voice, centroids[$0]!) < similarity(voice, centroids[$1]!) }!
                overlapped += 1
            }

            // The two words either side of each handover go to the clearly closer voice.
            let settled = labels
            var moved = 0
            for index in 0..<(words.count - 1) {
                let before = settled[index], after = settled[index + 1]
                guard before != after, let first = centroids[before], let second = centroids[after] else { continue }
                for neighbour in max(0, index - 1)...min(words.count - 1, index + 2) {
                    guard let voice = try print(neighbour) else { continue }
                    let toFirst = similarity(voice, first), toSecond = similarity(voice, second)
                    guard abs(toFirst - toSecond) >= Self.handoverMargin else { continue }
                    let winner = toFirst > toSecond ? before : after
                    if labels[neighbour] != winner { moved += 1 }
                    labels[neighbour] = winner
                }
            }
            Self.log.notice("""
                Voiceprints settled \(overlapped, privacy: .public) overlapped words and moved \
                \(moved, privacy: .public) at handovers, from \(embedded.count, privacy: .public) prints in \
                \(Date().timeIntervalSince(started), format: .fixed(precision: 1), privacy: .public)s
                """)
        } catch {
            // The turns alone are what every meeting had before; a failed print costs
            // the refinement, not the speakers.
            Self.log.error("Voiceprints failed, keeping the turns' speakers: \(error, privacy: .public)")
            return words.map { SpeakerAlignment.speakerId(at: $0.midpoint, in: sorted) }
        }
        return labels
    }

    /// Each speaker's average voiceprint, from their long turns that nobody else
    /// talks over, spread across the meeting.
    private func voices(of turns: [SpeakerTurn]) throws -> [String: [Float]] {
        var voices: [String: [Float]] = [:]
        for speaker in Set(turns.map(\.speakerId)) {
            let alone = turns.filter { turn in
                turn.speakerId == speaker && turn.end - turn.start >= Self.centroidTurnSeconds
                    && !turns.contains { $0.speakerId != speaker && $0.start < turn.end && $0.end > turn.start }
            }
            guard !alone.isEmpty else { continue }
            let step = max(1, alone.count / Self.centroidTurnsPerSpeaker)
            var sum: [Float]?
            for turn in stride(from: 0, to: alone.count, by: step).prefix(Self.centroidTurnsPerSpeaker).map({ alone[$0] }) {
                guard let voice = try embedding(from: turn.start, to: min(turn.end, turn.start + 8)) else { continue }
                sum = sum.map { zip($0, voice).map { $0 + $1 } } ?? voice
            }
            if let sum { voices[speaker] = Self.normalized(sum) }
        }
        return voices
    }

    /// A unit-length voiceprint of the audio between two moments, or nil for none.
    private func embedding(from start: TimeInterval, to end: TimeInterval) throws -> [Float]? {
        let span = read(max(0, start), end)
        guard !span.isEmpty else { return nil }

        let audioShape = fbankModel.modelDescription.inputDescriptionsByName["audio"]!.multiArrayConstraint!.shape
        let weightShape = embeddingModel.modelDescription.inputDescriptionsByName["weights"]!.multiArrayConstraint!.shape
        let window = audioShape.last!.intValue

        let audio = try MLMultiArray(shape: audioShape, dataType: .float32)
        let samples = audio.dataPointer.assumingMemoryBound(to: Float.self)
        samples.update(repeating: 0, count: audio.count)
        for index in 0..<min(window, audio.count) { samples[index] = span[index % span.count] }

        let features = try fbankModel.prediction(from: MLDictionaryFeatureProvider(dictionary: ["audio": audio]))
        guard let fbank = features.featureValue(for: "fbank_features")?.multiArrayValue else { return nil }

        let weights = try MLMultiArray(shape: weightShape, dataType: .float32)
        weights.dataPointer.assumingMemoryBound(to: Float.self).update(repeating: 1, count: weights.count)

        let output = try embeddingModel.prediction(from: MLDictionaryFeatureProvider(dictionary: [
            "fbank_features": fbank, "weights": weights,
        ]))
        guard let vector = output.featureValue(for: "embedding")?.multiArrayValue else { return nil }
        let values = Array(UnsafeBufferPointer(start: vector.dataPointer.assumingMemoryBound(to: Float.self), count: vector.count))
        return Self.normalized(values)
    }

    private func similarity(_ a: [Float], _ b: [Float]) -> Float {
        zip(a, b).reduce(0) { $0 + $1.0 * $1.1 }
    }

    private static func normalized(_ vector: [Float]) -> [Float] {
        let length = vector.reduce(0) { $0 + $1 * $1 }.squareRoot()
        return length > 0 ? vector.map { $0 / length } : vector
    }
}
