import Foundation
import os

/// A stretch of speech attributed to one speaker.
struct AlignedUtterance: Sendable, Equatable {
    let speakerId: String
    let text: String
    let start: TimeInterval
    let end: TimeInterval
}

/// Joins what was said to who said it.
///
/// The transcriber and the diarizer analyse the same audio independently and agree on
/// nothing but the clock, so every transcript run is matched to the speaker turn
/// covering the moment it was spoken.
///
/// The previous implementation divided the transcript across speakers *in proportion
/// to how long each spoke*, which produces plausible-looking output that is wrong
/// whenever anyone talks faster than anyone else. This uses real timestamps.
enum SpeakerAlignment {

    /// Identifier used when the diarizer has no opinion about a stretch of speech.
    static let unknownSpeaker = "unknown"

    /// How far a word may sit from the nearest speaker turn and still be credited to it.
    ///
    /// The diarizer drops short stretches it takes for silence, and a word landing in
    /// one of those still belongs to whoever was talking around it. A word further than
    /// this from every turn sits in a stretch the diarizer failed on, and crediting it
    /// to the nearest turn put a minute of speech in the mouth of whoever happened to
    /// speak next.
    private static let nearestTurnReach: TimeInterval = 2

    /// Attribute each transcript run, then merge neighbours by the same speaker.
    ///
    /// A pause no longer starts a new line. Splitting at three seconds of silence cut
    /// one person's train of thought into several lines; a line's scrubber now reaches
    /// the later sentences instead.
    ///
    /// The other side of a call does, in two passes, because the microphone and the
    /// call are aligned separately and a line shown whole would come before everything
    /// the other side said during it:
    /// 1. A word from another track in the silence between two runs ends the line.
    ///    "Got it." from the call at 0:14.9 fell between "Mississippi." and "So," on
    ///    the microphone.
    /// 2. A line from another track that begins during a line ends that line at the
    ///    next run. "You know, I've never been." began at 0:27.8, while the call was
    ///    still talking, so it had no silence to fall in; the call's line now breaks
    ///    before "That's one." at 0:27.84. Only lines found by the first pass count,
    ///    so the pieces this pass makes do not cut the other side's lines in turn.
    ///
    /// - Returns: Each track's lines, in the order of `tracks`.
    static func align(tracks: [Track]) -> [[AlignedUtterance]] {
        // Only the microphone, the first track, can hear another track: the call plays
        // through the speakers into it. Run on the call too, it dropped three words that
        // happened to match the person at the Mac.
        let heard = tracks.indices.map { index in
            index == 0 && tracks.count > 1
                ? withoutEcho(tracks[0], others: tracks.dropFirst().flatMap(\.segments))
                : tracks[index]
        }
        let firstPass = heard.indices.map { index in
            let others = heard.indices.filter { $0 != index }.flatMap { heard[$0].segments }
            return lines(of: heard[index], interruptions: others.map(\.midpoint).sorted())
        }
        return firstPass.indices.map { index in
            let starts = firstPass.indices.filter { $0 != index }
                .flatMap { firstPass[$0].compactMap(\.runs.first?.start) }
                .sorted()
            return firstPass[index]
                .flatMap { split($0, at: starts) }
                .compactMap(utterance)
        }
    }

    /// One recording's words and who spoke them.
    struct Track {
        var segments: [TimedTranscriptSegment]
        var turns: [SpeakerTurn]
        /// A speaker for each of `segments`, settled by voiceprint where the turns were
        /// in doubt (`SpeakerVotes`). Without it, each word goes to the turn under it.
        var labels: [String]? = nil
        /// Each word's loudness against the track's loudest speaker, in decibels.
        var levels: [Float]? = nil
    }

    /// How far below a track's loudest speaker a word must be to be taken for another
    /// track's echo, and how close in time that track must say the same word.
    ///
    /// On a 95-minute call on loudspeakers, 23 microphone words were quieter than −20 dB
    /// and matched a word the call said within 1.5 s; every one was a faint copy of the
    /// call ("go back to" at 52:38, under "I go back to the agenda").
    static let echoLevel: Float = -20
    static let echoWindow: TimeInterval = 1.5

    /// The track without words that are another track's echo.
    private static func withoutEcho(_ track: Track, others: [TimedTranscriptSegment]) -> Track {
        guard let levels = track.levels, levels.count == track.segments.count, !others.isEmpty else { return track }
        let spoken = others.sorted { $0.start < $1.start }
        let starts = spoken.map(\.start)
        func plain(_ text: String) -> String { text.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "'" } }
        let keep = track.segments.indices.filter { index in
            guard levels[index] < echoLevel else { return true }
            let word = track.segments[index]
            let text = plain(word.text)
            var low = 0, high = starts.count
            while low < high {
                let middle = (low + high) / 2
                if starts[middle] < word.start - echoWindow { low = middle + 1 } else { high = middle }
            }
            var other = low
            while other < spoken.count, spoken[other].start <= word.start + echoWindow {
                if plain(spoken[other].text) == text { return false }
                other += 1
            }
            return true
        }
        guard keep.count < track.segments.count else { return track }
        Log.meetings.notice("Dropped \(track.segments.count - keep.count, privacy: .public) words as another track's echo")
        return Track(segments: keep.map { track.segments[$0] }, turns: track.turns,
                     labels: track.labels.map { labels in keep.map { labels[$0] } },
                     levels: keep.map { levels[$0] })
    }

    /// One speaker's consecutive runs.
    private struct Line {
        let speakerId: String
        var runs: [TimedTranscriptSegment]
    }

    /// A track's runs joined into lines by speaker, ended wherever another track's
    /// word falls between two of them.
    ///
    /// A track with one speaker gives them every word. The microphone of a call is the
    /// person at the Mac, and their short "mm-hmm"s, which the turns miss, were left
    /// unattributed: 123 words of one call.
    private static func lines(of track: Track, interruptions: [TimeInterval]) -> [Line] {
        let turns = track.turns
        // No diarization, no attribution. Returning one "unattributed" utterance made
        // `hasSpeakerAttribution` true, which hid both the hint explaining that
        // speaker separation was unavailable and the error saying why — leaving a
        // Speakers list with a single nameless row and no way to find out.
        guard !turns.isEmpty else { return [] }

        let sortedTurns = turns.sorted { $0.start < $1.start }
        let speakers = Set(turns.map(\.speakerId))
        let labels = track.labels.flatMap { $0.count == track.segments.count ? $0 : nil }
        var lines: [Line] = []
        for index in track.segments.indices.sorted(by: { track.segments[$0].start < track.segments[$1].start }) {
            let run = track.segments[index]
            let speaker = speakers.count == 1 ? speakers.first!
                : labels?[index] ?? speakerId(at: run.midpoint, in: sortedTurns)
            if let last = lines.last?.runs.last, lines[lines.count - 1].speakerId == speaker,
               !contains(interruptions, after: last.end, upTo: run.start) {
                lines[lines.count - 1].runs.append(run)
            } else {
                lines.append(Line(speakerId: speaker, runs: [run]))
            }
        }
        return lines
    }

    /// A line cut before each run that another track's line began ahead of.
    private static func split(_ line: Line, at starts: [TimeInterval]) -> [Line] {
        guard let first = line.runs.first else { return [] }
        var pieces = [Line(speakerId: line.speakerId, runs: [first])]
        for run in line.runs.dropFirst() {
            let previous = pieces[pieces.count - 1].runs[pieces[pieces.count - 1].runs.count - 1]
            if contains(starts, after: previous.start, upTo: run.start) {
                pieces.append(Line(speakerId: line.speakerId, runs: [run]))
            } else {
                pieces[pieces.count - 1].runs.append(run)
            }
        }
        return pieces
    }

    private static func utterance(from line: Line) -> AlignedUtterance? {
        guard let first = line.runs.first, let last = line.runs.last else { return nil }
        let text = line.runs.reduce("") { joined($0, $1.text) }.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return AlignedUtterance(speakerId: line.speakerId, text: text, start: first.start, end: last.end)
    }

    /// Whether any of the sorted `times` falls after `start` and at or before `end`.
    private static func contains(_ times: [TimeInterval], after start: TimeInterval, upTo end: TimeInterval) -> Bool {
        guard end > start else { return false }
        var low = 0
        var high = times.count
        while low < high {
            let middle = (low + high) / 2
            if times[middle] <= start { low = middle + 1 } else { high = middle }
        }
        return low < times.count && times[low] <= end
    }

    /// Join two runs, putting back a space the transcriber left out.
    ///
    /// Runs inside one result carry their own leading space, but the first run of the
    /// next result does not, so the last word of one result and the first of the next
    /// were fused into one. A run that starts with punctuation is left attached.
    static func joined(_ first: String, _ second: String) -> String {
        guard let end = first.last, let start = second.first,
              !end.isWhitespace, start.isLetter || start.isNumber else {
            return first + second
        }
        return first + " " + second
    }

    /// Who was speaking at `time`.
    ///
    /// When several turns cover the instant, as they do where people talk over each
    /// other, the shortest wins. Taking the first to start credited the interjection to
    /// whoever had been talking longest, which is exactly the person who did not say it.
    ///
    /// Falls back to the nearest turn when nothing covers the instant, as long as it is
    /// within `nearestTurnReach`: the diarizer drops stretches it considers silence, and
    /// a word landing in one of those gaps still belongs to whoever was talking around
    /// it. Further away than that, the word is left unattributed.
    static func speakerId(at time: TimeInterval, in turns: [SpeakerTurn]) -> String {
        let covering = turns.filter { $0.covers(time) }
        if let shortest = covering.min(by: { $0.end - $0.start < $1.end - $1.start }) {
            return shortest.speakerId
        }

        let nearest = turns.min { first, second in
            distance(from: time, to: first) < distance(from: time, to: second)
        }

        guard let nearest, distance(from: time, to: nearest) <= nearestTurnReach else {
            return unknownSpeaker
        }
        return nearest.speakerId
    }

    private static func distance(from time: TimeInterval, to turn: SpeakerTurn) -> TimeInterval {
        if time < turn.start { return turn.start - time }
        if time > turn.end { return time - turn.end }
        return 0
    }

    /// Number speakers by when they first spoke, so labels match reading order.
    ///
    /// The diarizer's own ids reflect clustering order, which has no relationship to
    /// the order a reader meets them in.
    static func generatedLabels(for utterances: [AlignedUtterance]) -> [String: String] {
        var labels: [String: String] = [:]
        var next = 1

        for utterance in utterances where labels[utterance.speakerId] == nil {
            if utterance.speakerId == unknownSpeaker {
                labels[utterance.speakerId] = "Unattributed"
            } else {
                labels[utterance.speakerId] = "Speaker \(next)"
                next += 1
            }
        }

        return labels
    }
}
