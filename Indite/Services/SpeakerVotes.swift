import CoreML
import FluidAudio
import os

/// Decides who said each word from its voiceprint, using the speaker turns as a hint.
///
/// The turns say who was talking when, and a word used to go to the turn under it. The
/// turns change hands a word or two away from where the voice does, so the first word
/// of a reply stayed with the person before ("Yeah, ‖ you don't have any choice"), and
/// short spurious turns laid over the person talking took words from them.
///
/// Every word gets a voiceprint of its own audio. Each speaker's voice is the average
/// print of the words only their turns cover, and two voices that are nearly the same
/// are one person. Then the most likely sequence of speakers is decoded over all the
/// words: each word scores its similarity to each voice, plus a little for the speaker
/// whose turn it falls in, and each change of speaker costs a little. This is the
/// resegmentation step of diarization systems such as VBx, done per word.
///
/// Measured on four conversations with known speakers (a call's two channels mixed into
/// one, and three spliced from stretches of one voice, the last built after the
/// settings were chosen): words wrong fell from 229, 38, 21 and 38 with one speaker at
/// a time to 121, 20, 9 and 22, about half. Voting only on doubtful words reached 176,
/// 31, 11 and 21. Moving handovers onto pauses, asking the on-device language model,
/// NVIDIA's Sortformer and LS-EEND did no better or worse.
///
/// The voiceprint is computed as FluidAudio's own re-embedding does: the span repeated
/// to fill the model's 10-second window, its filterbank, then the embedding model with
/// every frame weighted.
struct SpeakerVotes {

    /// Audio either side of a word, so a short word carries enough voice to judge.
    static let padding: TimeInterval = 0.15
    /// What being inside a speaker's turn adds to a word's score for them.
    static let turnBonus: Float = 0.05
    /// What a change of speaker between two words costs.
    static let switchCost: Float = 0.1
    /// Voices closer than this are one person. Different people measured 0.02 to 0.19
    /// across five recordings; one person split in two measured 0.50 (the person at the
    /// Mac, whose "mm-hmm"s were filed as a second voice) and 0.88.
    static let sameVoice: Float = 0.35
    /// Words a speaker needs, alone in their turn, to have a voice of their own.
    static let wordsForVoice = 20

    let fbankModel: MLModel
    let embeddingModel: MLModel
    /// The track's audio at 16 kHz between two moments, in seconds.
    let read: (TimeInterval, TimeInterval) -> [Float]

    private static let log = Logger(subsystem: "com.indite.app", category: "Diarization")

    /// A speaker for each of `words`, in the order given.
    func labels(for words: [TimedTranscriptSegment], turns: [SpeakerTurn]) -> [String] {
        let sorted = turns.sorted { $0.start < $1.start }
        let byTurn = words.map { SpeakerAlignment.speakerId(at: $0.midpoint, in: sorted) }
        guard words.count > 1, Set(turns.map(\.speakerId)).count > 1 else { return byTurn }

        do {
            let started = Date()
            let prints = try words.map { try embedding(from: $0.start - Self.padding, to: $0.end + Self.padding) }

            // Each speaker's voice, from the words only their turns cover.
            var sums: [String: (sum: [Float], count: Int)] = [:]
            for (index, word) in words.enumerated() {
                let covering = Set(turns.filter { $0.covers(word.midpoint) }.map(\.speakerId))
                guard covering.count == 1, let speaker = covering.first, let print = prints[index] else { continue }
                let entry = sums[speaker]
                sums[speaker] = (entry.map { zip($0.sum, print).map { $0 + $1 } } ?? print, (entry?.count ?? 0) + 1)
            }
            let ranked = sums.filter { $0.value.count >= Self.wordsForVoice }.sorted { $0.value.count > $1.value.count }

            // Nearly the same voice is the same person: the smaller folds into the larger.
            var voices: [(id: String, print: [Float])] = []
            var sameAs: [String: String] = [:]
            for (speaker, entry) in ranked {
                let voice = Self.normalized(entry.sum)
                if let match = voices.first(where: { similarity(voice, $0.print) > Self.sameVoice }) {
                    sameAs[speaker] = match.id
                } else {
                    voices.append((speaker, voice))
                    sameAs[speaker] = speaker
                }
            }
            guard let only = voices.first else { return byTurn }
            guard voices.count > 1 else { return words.map { _ in only.id } }
            let hinted = byTurn.map { sameAs[$0] }

            // The best sequence of speakers over all the words (Viterbi).
            let count = voices.count
            func score(_ index: Int, _ voice: Int) -> Float {
                let print = prints[index].map { similarity($0, voices[voice].print) } ?? 0
                return print + (hinted[index] == voices[voice].id ? Self.turnBonus : 0)
            }
            var best = (0..<count).map { score(0, $0) }
            var from = [[Int]](repeating: [Int](repeating: 0, count: count), count: words.count)
            for index in 1..<words.count {
                var next = [Float](repeating: 0, count: count)
                for voice in 0..<count {
                    var choice = 0
                    var top = -Float.infinity
                    for previous in 0..<count {
                        let total = best[previous] - (previous == voice ? 0 : Self.switchCost)
                        if total > top { top = total; choice = previous }
                    }
                    from[index][voice] = choice
                    next[voice] = top + score(index, voice)
                }
                best = next
            }
            var voice = best.indices.max { best[$0] < best[$1] }!
            var path = [Int](repeating: 0, count: words.count)
            for index in stride(from: words.count - 1, through: 0, by: -1) {
                path[index] = voice
                voice = from[index][voice]
            }
            let labels = path.map { voices[$0].id }
            let changed = zip(labels, byTurn).filter { $0 != $1 }.count
            Self.log.notice("""
                Voiceprints: \(voices.count, privacy: .public) voices from \(ranked.count, privacy: .public) \
                clusters; \(changed, privacy: .public) of \(words.count, privacy: .public) words differ from the \
                turns; \(Date().timeIntervalSince(started), format: .fixed(precision: 1), privacy: .public)s
                """)
            return labels
        } catch {
            // The turns alone are what every meeting had before; a failed print costs
            // the refinement, not the speakers.
            Self.log.error("Voiceprints failed, keeping the turns' speakers: \(error, privacy: .public)")
            return byTurn
        }
    }

    /// A unit-length voiceprint of the audio between two moments, or nil for none.
    ///
    /// In its own autorelease pool: each prediction allocates Neural Engine buffers,
    /// and 42,000 in one loop ran out of memory ("Failed to allocate E5 buffer").
    private func embedding(from start: TimeInterval, to end: TimeInterval) throws -> [Float]? {
        try autoreleasepool { try voiceprint(from: start, to: end) }
    }

    private func voiceprint(from start: TimeInterval, to end: TimeInterval) throws -> [Float]? {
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
        guard values.allSatisfy(\.isFinite) else { return nil }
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
