import Foundation
import os
import AVFoundation
import FluidAudio

/// One stretch of audio attributed to one speaker.
struct SpeakerTurn: Sendable, Equatable {
    /// The diarizer's own identifier, stable across the meeting.
    let speakerId: String
    let start: TimeInterval
    let end: TimeInterval

    func covers(_ time: TimeInterval) -> Bool {
        time >= start && time < end
    }
}

/// Speaker diarization over a whole meeting, using pyannote community-1 through
/// FluidAudio's CoreML port.
///
/// The meeting's audio is written to a temporary file as it is captured, and the
/// speakers are separated once, over the whole of it, when the meeting ends. Every
/// voice is compared with every other across the recording, instead of being
/// matched speaker by speaker as 30-second chunks arrived.
///
/// Measured on the 16 AMI test meetings of four people, against their reference
/// labels: 18.4% error, where the chunked model we used before made 27.4%, and the
/// right number of speakers in 12 meetings rather than 5. It confuses one speaker
/// for another about a fifth as often. The chunked model tended to invent people,
/// up to nine in a meeting of four.
///
/// An actor rather than a class: the pipeline is CPU-bound, and running it on the
/// main actor would stall the UI while a long meeting is separated.
actor MeetingDiarizer {

    /// What FluidAudio's models expect.
    static let sampleRate = 16_000

    /// This track's audio at 16 kHz mono, written as it arrives.
    ///
    /// On disk rather than in memory: an hour is about 230 MB of float samples. One
    /// fixed name per track, the microphone and the call, so a crash leaves at most one
    /// file for each behind, and the next launch deletes them. An import never opens
    /// one: when imports shared this file, an import deleted a live meeting's audio and
    /// the meeting ended with no speakers.
    private let recordingURL: URL

    private static let filePrefix = "meeting-diarization"

    /// - Parameter track: Names this diarizer's file. A meeting recording a call runs
    ///   one diarizer for the microphone and one for the call.
    init(track: String = "microphone") {
        recordingURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(Self.filePrefix)-\(track).caf")
    }

    /// Delete the audio a crash left behind. Called at launch, before any meeting can
    /// start, so no live meeting is writing it.
    static func removeLeftoverRecording() {
        let folder = FileManager.default.temporaryDirectory
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        for name in names where name.hasPrefix(filePrefix) && name.hasSuffix(".caf") {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    private static let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: Double(sampleRate),
        channels: 1,
        interleaved: false
    )!

    // MARK: - State

    private var pipeline: Pipeline?
    /// Kept for the voiceprints that settle doubtful words (`SpeakerVotes`).
    private var models: OfflineDiarizerModels?
    private var recording: AVAudioFile?

    /// Total audio handed to this diarizer.
    ///
    /// The meeting's master clock. The turns are stamped against it, so a resumed
    /// session must offset its transcript by this value or the two analyses stop
    /// describing the same moment.
    private(set) var receivedSeconds: TimeInterval = 0

    /// Audio that reached this diarizer but could not be written to its file.
    ///
    /// Speaker separation runs on the file, so turns after a lost stretch come out
    /// early by its length against the transcript. Kept so the meeting can say so
    /// rather than show speakers that look right and are not.
    private(set) var lostSeconds: TimeInterval = 0

    // MARK: - Lifecycle

    /// Load the CoreML models from disk, and open the file the audio goes into.
    func prepare() async throws {
        guard pipeline == nil else { return }
        try await loadModels()

        try? FileManager.default.removeItem(at: recordingURL)
        recording = try AVAudioFile(
            forWriting: recordingURL,
            settings: Self.format.settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        receivedSeconds = 0
        lostSeconds = 0
        Log.diarization.notice("Ready")
    }

    /// Load the CoreML models from disk, and nothing else.
    ///
    /// An import calls this rather than `prepare()`, because it separates samples held
    /// in memory and must not touch the file a live meeting is writing.
    ///
    /// Throws when the models are not installed rather than fetching them: a meeting is
    /// the wrong moment to start a download, and the recording path stays offline.
    func loadModels() async throws {
        guard pipeline == nil else { return }

        // Starting a meeting must not reach the network: the models are installed from
        // Settings, deliberately, before any of this runs.
        guard DiarizationModelStore.isInstalled else {
            throw DiarizationModelStore.ModelStoreError.notInstalled
        }

        let models = try await OfflineDiarizerModels.load(from: DiarizationModelStore.modelsRoot)
        // pyannote's own step and no minimum segment, rather than FluidAudio's
        // faster default. The default found no speaker for 4 s in the middle of a
        // sentence, and the end of it went to the other person. These settings found
        // the missing second. Measured against the default: AMI error 18.4% against
        // 19.3%; a 28-minute two-person meeting 63 of 65 lines right against 59, with
        // none left unattributed; at half the speed, about 10 s for 30 minutes. The
        // cost seen was one phantom speaker holding 2 s of that meeting.
        //
        // Clusters cut at 0.8 rather than pyannote's 0.6. On a 95-minute call the host
        // came out as two speakers whose voiceprints were 0.50 apart; different people
        // were 1.25 to 1.45 apart on that call and on three other meetings, none of which
        // changed at 0.8.
        var config = OfflineDiarizerConfig.default
        config.segmentation.stepRatio = 0.1
        config.embedding.minSegmentDurationSeconds = 0
        config.clustering.threshold = 0.8
        // Turns may overlap, so a word spoken while two people talk goes to the shorter
        // turn, usually the person cutting in (`SpeakerAlignment.speakerId`). With one
        // speaker at a time, a "yeah" said under someone else's sentence was theirs. On
        // a 95-minute call this moved 249 of 13,743 words on the call's side.
        config.postProcessing.exclusiveSegments = false
        // Stretches no voiceprint claimed are printed again and given to the closest
        // voice. On a call mixed into one track this cut wrong words from 281 to 263,
        // and changed nothing on two spliced conversations.
        config.zeroVoteReembed = .init(enabled: true)
        let manager = OfflineDiarizerManager(config: config)
        manager.initialize(models: models)
        pipeline = Pipeline(manager: manager)
        self.models = models
    }

    /// Add newly captured audio to the recording.
    func append(_ samples: [Float]) {
        guard let recording, !samples.isEmpty,
              let buffer = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: AVAudioFrameCount(samples.count))
        else { return }

        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { source in
            buffer.floatChannelData![0].update(from: source.baseAddress!, count: samples.count)
        }
        do {
            try recording.write(from: buffer)
            receivedSeconds += Double(samples.count) / Double(Self.sampleRate)
        } catch {
            lostSeconds += Double(samples.count) / Double(Self.sampleRate)
            Log.diarization.error("Could not keep audio for speaker separation: \(error, privacy: .public)")
        }
    }

    /// Who spoke on a track: the turns, and a speaker and loudness for each word.
    struct Separation: Sendable {
        var turns: [SpeakerTurn] = []
        /// A speaker for each word handed in, in the same order, with the words the
        /// turns left in doubt settled by voiceprint. Nil without turns.
        var labels: [String]?
        /// Each word's loudness against the track's loudest speaker, in decibels.
        var levels: [Float]?
    }

    /// Separate the speakers over everything recorded, and delete the recording.
    ///
    /// Throws when separation fails or no audio reached it, so the meeting can say why
    /// it has no speakers rather than look as if separation never ran.
    ///
    /// - Parameter words: The track's words on the same clock as its audio.
    func finish(words: [TimedTranscriptSegment]) async throws -> Separation {
        guard let pipeline, recording != nil else { return Separation() }
        recording = nil  // Closes the file.
        defer { try? FileManager.default.removeItem(at: recordingURL) }

        // An empty file means the audio never arrived or never could be written, not
        // that nobody spoke. FluidAudio reports all three as "no speech", so the
        // difference is told here.
        guard receivedSeconds > 0 else {
            throw lostSeconds > 0 ? SeparationError.notWritten : SeparationError.noAudio
        }

        let started = Date()
        let result: DiarizationResult
        do {
            result = try await pipeline.manager.process(recordingURL)
        } catch OfflineDiarizationError.noSpeechDetected {
            // Audio arrived and none of it was speech: no turns is a result, not a failure.
            Log.diarization.notice("Found no speech in \(Int(self.receivedSeconds), privacy: .public)s")
            return Separation()
        }
        guard let file = try? AVAudioFile(forReading: recordingURL) else { return Separation(turns: Self.turns(from: result)) }
        let separation = separate(result, words: words) { Self.samples(from: $0, to: $1, in: file) }
        Log.diarization.notice("""
            Separated \(Int(self.receivedSeconds), privacy: .public)s into \
            \(Set(separation.turns.map(\.speakerId)).count, privacy: .public) speakers in \
            \(Date().timeIntervalSince(started), format: .fixed(precision: 1), privacy: .public)s
            """)
        return separation
    }

    /// Diarize a complete recording in one pass, for imported files.
    func diarizeWholeRecording(_ samples: [Float], words: [TimedTranscriptSegment]) async throws -> Separation {
        guard let pipeline else { return Separation() }
        // Empty when the file held nothing that could be read, which is not silence.
        guard !samples.isEmpty else { throw SeparationError.noAudio }
        do {
            let result = try await pipeline.manager.process(audio: samples)
            return separate(result, words: words) { Self.samples(from: $0, to: $1, in: samples) }
        } catch OfflineDiarizationError.noSpeechDetected {
            return Separation()
        }
    }

    /// The turns without murmurs, each word's speaker, and each word's loudness.
    private func separate(
        _ result: DiarizationResult,
        words: [TimedTranscriptSegment],
        read: @escaping (TimeInterval, TimeInterval) -> [Float]
    ) -> Separation {
        let (turns, loudest) = Self.withoutQuietSpeakers(Self.turns(from: result)) { turn in
            Self.decibels(read(turn.start, turn.end))
        }
        guard !turns.isEmpty else { return Separation() }
        let labels = models.map { models in
            SpeakerVotes(fbankModel: models.fbankModel, embeddingModel: models.embeddingModel, read: read)
                .labels(for: words, turns: turns)
        }
        let levels = loudest.map { loudest in
            words.map { (Self.decibels(read($0.start, $0.end)) ?? -120) - loudest }
        }
        return Separation(turns: turns, labels: labels, levels: levels)
    }

    func reset() {
        pipeline = nil
        models = nil
        // Only the instance that opened the file deletes it, so resetting any other
        // diarizer cannot take a live meeting's audio.
        if recording != nil {
            recording = nil
            try? FileManager.default.removeItem(at: recordingURL)
        }
        receivedSeconds = 0
        lostSeconds = 0
    }

    /// FluidAudio's manager is not marked Sendable. It is only ever used from this
    /// actor, one call at a time, which is what makes handing it to its own async
    /// methods safe.
    private final class Pipeline: @unchecked Sendable {
        let manager: OfflineDiarizerManager
        init(manager: OfflineDiarizerManager) { self.manager = manager }
    }

    enum SeparationError: LocalizedError {
        case noAudio
        case notWritten
        var errorDescription: String? {
            switch self {
            case .noAudio: "It received no audio."
            case .notWritten: "Its audio could not be written to disk."
            }
        }
    }

    /// How far below the loudest speaker on a track a speaker may be and still be a
    /// person, in decibels.
    ///
    /// With a call's echo taken out of the microphone, what is left of it is a murmur
    /// the diarizer still counts as a voice: on a 95-minute call, 1,011 turns 27 dB
    /// below the person at the Mac. People in one room were within 5 dB of each other
    /// in every meeting measured.
    static let quietestSpeaker: Float = 15

    /// The turns without speakers far quieter than the loudest, whose words then go to
    /// whoever spoke nearest them, and the loudest speaker's median level.
    static func withoutQuietSpeakers(
        _ turns: [SpeakerTurn],
        level: (SpeakerTurn) -> Float?
    ) -> (turns: [SpeakerTurn], loudest: Float?) {
        let levels = Dictionary(grouping: turns, by: \.speakerId).compactMapValues { speakerTurns -> Float? in
            let measured = speakerTurns.compactMap(level).sorted()
            return measured.isEmpty ? nil : measured[measured.count / 2]
        }
        guard let loudest = levels.values.max() else { return (turns, nil) }
        let quiet = Set(levels.filter { $0.value < loudest - quietestSpeaker }.keys)
        guard !quiet.isEmpty else { return (turns, loudest) }
        Log.diarization.notice("Dropped \(quiet.count, privacy: .public) speakers more than \(Int(quietestSpeaker), privacy: .public) dB below the loudest")
        return (turns.filter { !quiet.contains($0.speakerId) }, loudest)
    }

    /// The samples between two moments of audio held in memory.
    private static func samples(from start: TimeInterval, to end: TimeInterval, in samples: [Float]) -> [Float] {
        let first = max(0, Int(start * Double(sampleRate)))
        let last = min(samples.count, Int(end * Double(sampleRate)))
        return last > first ? Array(samples[first..<last]) : []
    }

    /// The samples between two moments of a file.
    private static func samples(from start: TimeInterval, to end: TimeInterval, in file: AVAudioFile) -> [Float] {
        let rate = file.processingFormat.sampleRate
        let first = AVAudioFramePosition(max(0, start) * rate)
        guard first < file.length else { return [] }
        let count = AVAudioFrameCount(min(Double(file.length - first), (end - max(0, start)) * rate))
        guard count > 0, let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count) else { return [] }
        file.framePosition = first
        guard (try? file.read(into: buffer, frameCount: count)) != nil, let channel = buffer.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
    }

    private static func decibels<C: Collection>(_ samples: C) -> Float? where C.Element == Float {
        guard !samples.isEmpty else { return nil }
        let power = samples.reduce(Float(0)) { $0 + $1 * $1 } / Float(samples.count)
        return 10 * log10(power + 1e-12)
    }

    private static func turns(from result: DiarizationResult) -> [SpeakerTurn] {
        result.segments
            .map { segment in
                SpeakerTurn(
                    speakerId: segment.speakerId,
                    start: TimeInterval(segment.startTimeSeconds),
                    end: TimeInterval(segment.endTimeSeconds)
                )
            }
            .sorted { $0.start < $1.start }
    }
}

// MARK: - File Reading

/// Reads a whole audio file as the mono float the diarizer expects.
///
/// Lets an already-recorded meeting be speaker-separated on import, not just one
/// captured live.
enum AudioFileSamples {

    /// Decode `url` to 16 kHz mono float, resampling whatever it holds.
    static func read(from url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)

        guard let target = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(MeetingDiarizer.sampleRate),
            channels: 1,
            interleaved: false
        ) else { throw AudioFileError.unsupportedFormat }

        guard let converter = AVAudioConverter(from: file.processingFormat, to: target) else {
            throw AudioFileError.unsupportedFormat
        }
        // Mixed to mono rather than remapped, which keeps only the first channel: a
        // call recorded with each side on its own channel would lose one side.
        converter.downmix = true

        // Read in chunks so an hour-long file does not arrive as one enormous buffer.
        let framesPerChunk: AVAudioFrameCount = 1 << 16
        var samples: [Float] = []
        var finished = false

        while !finished {
            let ratio = target.sampleRate / file.processingFormat.sampleRate
            let capacity = AVAudioFrameCount(Double(framesPerChunk) * ratio) + 1024

            guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else {
                throw AudioFileError.unsupportedFormat
            }

            var conversionError: NSError?
            let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
                guard let input = AVAudioPCMBuffer(
                    pcmFormat: file.processingFormat,
                    frameCapacity: framesPerChunk
                ) else {
                    inputStatus.pointee = .endOfStream
                    return nil
                }

                do {
                    try file.read(into: input, frameCount: framesPerChunk)
                } catch {
                    inputStatus.pointee = .endOfStream
                    return nil
                }

                if input.frameLength == 0 {
                    inputStatus.pointee = .endOfStream
                    return nil
                }

                inputStatus.pointee = .haveData
                return input
            }

            if let conversionError { throw conversionError }
            if status == .endOfStream || output.frameLength == 0 { finished = true }

            if let channel = output.floatChannelData?[0], output.frameLength > 0 {
                samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
            }
        }

        return samples
    }

    enum AudioFileError: LocalizedError {
        case unsupportedFormat
        var errorDescription: String? { "That audio format could not be read." }
    }
}

// MARK: - Audio Conversion

/// Resamples microphone buffers to the 16 kHz mono float the diarizer expects.
///
/// Separate from the actor because conversion happens on the audio thread, where
/// hopping to an actor per buffer would be wasteful.
final class DiarizationAudioConverter: @unchecked Sendable {

    private let targetFormat: AVAudioFormat
    private let converter = BufferConverter()

    init?() {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(MeetingDiarizer.sampleRate),
            channels: 1,
            interleaved: false
        ) else { return nil }
        self.targetFormat = format
    }

    /// Convert one buffer to the diarizer's format: one channel of it, or a mix of all.
    func floats(from buffer: AVAudioPCMBuffer, channel: Int? = nil) -> [Float]? {
        let source = channel.flatMap { buffer.channel($0) } ?? buffer
        guard let output = try? converter.convertBuffer(source, to: targetFormat),
              output.frameLength > 0,
              let channel = output.floatChannelData?[0] else {
            return nil
        }
        return Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
    }
}
