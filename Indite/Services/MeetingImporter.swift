import Foundation
import AVFoundation
import Observation
import SwiftData
import os

#if os(macOS)

/// Turns a recording made elsewhere into a meeting: a transcript, speakers where the
/// models are installed, and the audio kept beside it.
///
/// Import used to have a window of its own, with its own view of the transcript, that
/// ended by saying the result was in Meetings. It starts in the Meetings window now
/// and shows its progress as a row in the list, where the meeting will appear.
@MainActor
@Observable
final class MeetingImporter {

    /// One import under way, for the list to show.
    struct Job: Identifiable, Equatable {
        let id = UUID()
        let name: String
        var phase: String
        /// The meeting being transcribed again, or nil for an import.
        var meetingID: PersistentIdentifier?
    }

    private(set) var jobs: [Job] = []

    /// Why the last import failed or fell short, until it is dismissed.
    var lastError: String?

    private static let log = Logger(subsystem: "com.indite.app", category: "FileTranscribe")

    /// Import one file and return the meeting it became, or nil when it could not be read.
    @discardableResult
    func importRecording(at url: URL, settings: AppSettings, in context: ModelContext) async -> Meeting? {
        // Opened the way the transcriber opens it, so a file is turned away only when
        // the run would fail on it. A list of extensions refused formats it reads, such
        // as .aifc and .m4b.
        guard let file = try? AVAudioFile(forReading: url) else {
            lastError = "\(url.lastPathComponent) has no audio Indite can read."
            return nil
        }
        let length = Double(file.length) / file.fileFormat.sampleRate

        var job = Job(name: url.lastPathComponent, phase: "Transcribing…")
        jobs.append(job)
        defer { jobs.removeAll { $0.id == job.id } }
        func enter(_ phase: String) {
            job.phase = phase
            if let index = jobs.firstIndex(where: { $0.id == job.id }) { jobs[index] = job }
        }

        do {
            let (text, segments) = try await FileTranscriber.transcribe(
                fileURL: url,
                vocabulary: settings.vocabularyHints
            )

            // Speakers whenever the models are there, as for a recorded meeting. It
            // used to be a switch to set per file, and a one-voice recording loses
            // nothing by being found to have one voice.
            var separation = MeetingDiarizer.Separation()
            if DiarizationModelStore.isInstalled {
                enter("Separating speakers…")
                do {
                    // A new diarizer for each import, so it loads the models installed
                    // now. One kept across imports never reloaded after an update.
                    let diarizer = MeetingDiarizer()
                    try await diarizer.loadModels()
                    // Decoded off the main actor: reading an hour-long file is one
                    // synchronous pass.
                    let samples = try await Task.detached {
                        try AudioFileSamples.read(from: url)
                    }.value
                    separation = try await diarizer.diarizeWholeRecording(samples, words: segments)
                } catch {
                    // Losing speaker labels should not lose the transcript.
                    lastError = "Speaker separation failed: \(error.localizedDescription)"
                }
            }

            enter("Saving…")
            // The placeholder, as a recorded meeting starts with, so the title writer
            // replaces it. Named after its file, an import of a recording called by
            // a UUID was listed as that UUID, and no writer touched it.
            let meeting = Meeting(title: Meeting.placeholderTitle)
            context.insert(meeting)

            // Dated when the recording was made. It used to be dated now, less its
            // length, so a recording from last month was filed under today.
            let made = (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date().addingTimeInterval(-length)
            meeting.startedAt = made
            meeting.endedAt = made.addingTimeInterval(length)
            meeting.recordedDuration = length
            meeting.rawTranscript = TextProcessor.process(text, replacements: settings.wordReplacements)

            let attributed = meeting.applyAttribution(
                tracks: [SpeakerAlignment.Track(segments: segments, turns: separation.turns,
                                                labels: separation.labels, levels: separation.levels)],
                vocabulary: settings.vocabularyHints,
                replacements: settings.wordReplacements,
                in: context
            )

            // The audio comes along when recordings are kept and there are lines to
            // play it by, as for a recorded meeting. An import used to keep none, so
            // its lines could not be checked against what was said.
            if attributed, settings.keepMeetingAudio {
                enter("Copying the audio…")
                let name = "\(UUID().uuidString).m4a"
                do {
                    try await Self.copyAudio(from: url, to: MeetingAudioStore.url(forFileNamed: name))
                    meeting.audioFileName = name
                    MeetingWordTimings.save(tracks: [segments], forRecording: name)
                } catch {
                    Self.log.error("Could not keep the imported audio: \(error, privacy: .public)")
                    lastError = "The transcript was imported, but its audio could not be kept: \(error.localizedDescription)"
                }
            }

            context.saveOrLog()
            return meeting

        } catch {
            lastError = "\(url.lastPathComponent) could not be imported: \(error.localizedDescription)"
            return nil
        }
    }

    /// Transcribe a meeting's recording again and replace its transcript and speakers.
    ///
    /// For a call recorded on loudspeakers before the echo filter, whose microphone
    /// track holds every remote line a second time. The recording keeps the microphone
    /// and the call as two channels; the call is taken out of the microphone as a live
    /// meeting now does, and each is transcribed and separated into speakers on its
    /// own. Names given to speakers are lost, since the speakers are found anew.
    ///
    /// - Parameter asCopy: Leave the meeting as it is and save the result as a new
    ///   meeting with a copy of the recording, so corrections made by hand survive to
    ///   compare against.
    func transcribeAgain(_ meeting: Meeting, asCopy: Bool = false, settings: AppSettings, in context: ModelContext) async {
        guard let name = meeting.audioFileName else { return }
        let recording = MeetingAudioStore.url(forFileNamed: name)

        var job = Job(name: meeting.title, phase: "Transcribing again…", meetingID: meeting.persistentModelID)
        jobs.append(job)
        defer { jobs.removeAll { $0.id == job.id } }
        func enter(_ phase: String) {
            job.phase = phase
            if let index = jobs.firstIndex(where: { $0.id == job.id }) { jobs[index] = job }
        }

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }

        do {
            let trackFiles = try await Task.detached {
                try Self.splitTracks(of: recording, into: folder)
            }.value

            var tracks: [SpeakerAlignment.Track] = []
            for (index, file) in trackFiles.enumerated() {
                let side = trackFiles.count > 1 ? (index == 0 ? "the microphone" : "the call") : "the recording"
                enter("Transcribing \(side)…")
                let (_, segments) = try await FileTranscriber.transcribe(fileURL: file, vocabulary: settings.vocabularyHints)

                // The meeting's lines are replaced only by lines with speakers. A failed
                // separation once left a meeting with its plain text and no lines.
                guard DiarizationModelStore.isInstalled else {
                    throw DiarizationModelStore.ModelStoreError.notInstalled
                }
                enter("Separating speakers on \(side)…")
                let diarizer = MeetingDiarizer()
                try await diarizer.loadModels()
                let samples = try await Task.detached { try AudioFileSamples.read(from: file) }.value
                let separation = try await diarizer.diarizeWholeRecording(samples, words: segments)
                tracks.append(SpeakerAlignment.Track(segments: segments, turns: separation.turns,
                                                     labels: separation.labels, levels: separation.levels))
            }

            enter("Saving…")
            let meeting = asCopy ? try Self.copy(of: meeting, in: context) : meeting
            let name = meeting.audioFileName ?? name
            for utterance in meeting.utterances { context.delete(utterance) }
            for speaker in meeting.speakers { context.delete(speaker) }
            meeting.utterances = []
            meeting.speakers = []
            let text = tracks.flatMap(\.segments)
                .sorted { $0.start < $1.start }
                .reduce("") { SpeakerAlignment.joined($0, $1.text) }
                .trimmingCharacters(in: .whitespacesAndNewlines)
            meeting.rawTranscript = TextProcessor.process(text, replacements: settings.wordReplacements)
            _ = meeting.applyAttribution(
                tracks: tracks,
                vocabulary: settings.vocabularyHints,
                replacements: settings.wordReplacements,
                in: context
            )
            MeetingWordTimings.save(tracks: tracks.map(\.segments), forRecording: name)
            context.saveOrLog()
            Self.log.notice("Transcribed a meeting again: \(meeting.utterances.count, privacy: .public) utterances")
        } catch {
            Self.log.error("Could not transcribe a meeting again: \(error, privacy: .public)")
            lastError = "The meeting could not be transcribed again: \(error.localizedDescription)"
        }
    }

    /// A new meeting with the same title, times and a recording of its own.
    private static func copy(of meeting: Meeting, in context: ModelContext) throws -> Meeting {
        let copy = Meeting(title: "\(meeting.title) (copy)", startedAt: meeting.startedAt)
        copy.endedAt = meeting.endedAt
        copy.recordedDuration = meeting.recordedDuration
        if let source = meeting.audioFileName {
            let name = "\(UUID().uuidString).m4a"
            try FileManager.default.copyItem(at: MeetingAudioStore.url(forFileNamed: source),
                                             to: MeetingAudioStore.url(forFileNamed: name))
            copy.audioFileName = name
        }
        context.insert(copy)
        return copy
    }

    /// The recording as one file per track: the microphone without the call, then the
    /// call, for a recording of a call; the recording itself otherwise.
    nonisolated private static func splitTracks(of recording: URL, into folder: URL) throws -> [URL] {
        let source = try AVAudioFile(forReading: recording)
        let format = source.processingFormat
        guard format.channelCount == 2, !format.isInterleaved,
              let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate,
                                       channels: 1, interleaved: false) else { return [recording] }

        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let urls = [folder.appendingPathComponent("microphone.caf"), folder.appendingPathComponent("call.caf")]
        let outputs = try urls.map { try AVAudioFile(forWriting: $0, settings: mono.settings) }

        // The filter's output trails its input, so that much is skipped at the start
        // and made up with silence at the end, to keep the two tracks on one clock.
        let canceller = EchoCanceller(sampleRate: format.sampleRate)
        var skip = canceller.latency
        let chunk: AVAudioFrameCount = 1 << 15
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else { return [recording] }

        func write(_ buffer: AVAudioPCMBuffer, from offset: Int) throws {
            let frames = Int(buffer.frameLength)
            for (index, output) in outputs.enumerated() {
                let start = index == 0 ? offset : 0
                let count = index == 0 ? frames - offset : frames
                guard count > 0, let piece = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: AVAudioFrameCount(count)),
                      let channels = buffer.floatChannelData else { continue }
                piece.frameLength = AVAudioFrameCount(count)
                piece.floatChannelData![0].update(from: channels[index] + start, count: count)
                try output.write(from: piece)
            }
        }

        // Read only what is left: a read at the end throws end-of-file (-39) rather
        // than returning nothing.
        while source.framePosition < source.length {
            let remaining = AVAudioFrameCount(source.length - source.framePosition)
            try source.read(into: buffer, frameCount: min(chunk, remaining))
            let frames = Int(buffer.frameLength)
            guard frames > 0, let channels = buffer.floatChannelData else { break }
            canceller.process(microphone: channels[0], call: channels[1], count: frames)
            let offset = min(skip, frames)
            skip -= offset
            try write(buffer, from: offset)
        }

        // Flush what the filter still holds, against silence on the call.
        let tail = canceller.latency
        if let flush = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(tail)),
           let channels = flush.floatChannelData {
            flush.frameLength = AVAudioFrameCount(tail)
            channels[0].update(repeating: 0, count: tail)
            channels[1].update(repeating: 0, count: tail)
            canceller.process(microphone: channels[0], call: channels[1], count: tail)
            // Only the microphone needs the flushed samples; the call is already whole.
            guard let piece = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: AVAudioFrameCount(tail)) else { return urls }
            piece.frameLength = AVAudioFrameCount(tail)
            piece.floatChannelData![0].update(from: channels[0], count: tail)
            try outputs[0].write(from: piece)
        }
        return urls
    }

    /// Write a file's audio into the store as AAC, whatever it came as.
    ///
    /// Re-encoded rather than copied: the source may be a video, or an hour of
    /// uncompressed audio at twenty times the size the store keeps a meeting at.
    @concurrent
    private static func copyAudio(from source: URL, to destination: URL) async throws {
        let asset = AVURLAsset(url: source)
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try await export.export(to: destination, as: .m4a)
    }
}

#endif
