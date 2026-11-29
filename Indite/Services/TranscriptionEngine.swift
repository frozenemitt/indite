import AVFoundation
import Foundation
import Speech
import Observation
import CoreMedia
import os

#if os(macOS)
import CoreAudio
#endif

/// Unified transcription engine for background voice-to-text
/// Uses Apple's modern SpeechAnalyzer API (iOS 26+/macOS 26+)
@MainActor
@Observable
final class TranscriptionEngine {

    // MARK: - Published State

    /// How far along the one session this engine runs is.
    ///
    /// A plain `isRecording` flag could only be true once everything was built and
    /// false the moment teardown began, which left the engine looking free for the
    /// few hundred milliseconds either side. Every guard that asked got the wrong
    /// answer there: a released hotkey did not stop a session that was still coming
    /// up, and a second dictation walked into the middle of the first one's finish
    /// and took its transcript with it.
    enum SessionPhase: Sendable, Equatable {
        /// Nobody holds the engine.
        case idle
        /// Claimed and being built, or reserved by a caller that is not ready yet.
        case starting
        /// Live and transcribing.
        case recording
        /// Finalizing. The claim is still held, so nothing else may start.
        case stopping
    }

    private(set) var phase: SessionPhase = .idle

    /// Whether audio is being transcribed right now.
    var isRecording: Bool { phase == .recording }

    /// Whether anyone holds the engine, at any stage. This is the claim guard.
    var isBusy: Bool { phase != .idle }

    /// Who a running session belongs to.
    ///
    /// One engine serves both dictation and meetings, so `isRecording` alone cannot
    /// say whose session it is. Without this, a hotkey press during a meeting tears
    /// down the meeting's session while the meeting UI carries on as if recording.
    private(set) var owner: SessionOwner?

    /// Loudness per frequency band, 0 to 1, low to high.
    ///
    /// One value per bar of the dictation overlay's band, read off the buffers already
    /// on their way to the analyzer so nothing opens the microphone twice. Empty until
    /// a recording starts, and not computed at all when nothing is drawing it.
    private(set) var spectrum: [Double] = []

    /// Whether the audio loop computes the band.
    ///
    /// Read on every buffer rather than fixed when a session starts, so a panel
    /// switched on mid-meeting starts moving at once instead of at the next resume.
    /// Behind a lock because the audio loop reads it off the main actor.
    @ObservationIgnored private let spectrumWanted = OSAllocatedUnfairLock(initialState: false)

    /// Whether the microphone has delivered any audio in this session, or in the last
    /// one once it has stopped. The first buffer takes about 100 ms to arrive, so a key
    /// let go before then recorded nothing at all.
    var receivedAudio: Bool { audioArrived.withLock { $0 } }
    @ObservationIgnored private let audioArrived = OSAllocatedUnfairLock(initialState: false)

    #if os(macOS)
    /// The microphone this session records from, resolved as its capture started.
    private(set) var microphone: AudioDeviceID?
    #endif

    /// What the microphone's buffers have shown so far, kept by the audio loop. Nil
    /// until a capture has started; kept after it stops, so the end of a dictation can
    /// ask whether any sound came.
    var microphoneSignal: MicrophoneSignal? { signal.withLock { $0 } }
    @ObservationIgnored private let signal = OSAllocatedUnfairLock<MicrophoneSignal?>(initialState: nil)

    var publishesSpectrum: Bool {
        get { spectrumWanted.withLock { $0 } }
        set { spectrumWanted.withLock { $0 = newValue } }
    }

    private(set) var currentTranscript = ""
    private(set) var volatileText = ""  // Live, unconfirmed text

    /// The user's listed words for the session running now.
    private var vocabulary: [String] = []

    /// Names read from the screen for this dictation. They count as listed words, but
    /// never override one of the user's own; see `Vocabulary`.
    private var screenTerms: [String] = []

    /// This dictation's finished results, kept with their timed runs for the spotter.
    private var vocabularySegments: [Vocabulary.Segment] = []
    private var spotterSession: VocabularySpotter.Session?

    /// Hand over the names on screen once they have been read, a moment into the dictation.
    func useScreenTerms(_ terms: [String]) {
        guard phase == .recording || phase == .starting else { return }
        screenTerms = terms
    }

    private(set) var error: TranscriptionEngineError?

    /// Finalized transcript runs with the audio time range each covers.
    ///
    /// Meeting mode aligns these against diarizer segments to decide who said what.
    /// Populated only while `collectTimedSegments` is on, since plain dictation has no
    /// use for them.
    private(set) var timedSegments: [TimedTranscriptSegment] = []

    /// Collect `timedSegments` during this recording.
    var collectTimedSegments = false

    /// The one channel to transcribe, or nil to transcribe a mix of them all.
    ///
    /// A meeting recording a call sets 0, the microphone, and transcribes the call's
    /// channel separately. One recognizer on a mix of both followed whichever side
    /// was louder: a voice over a video through headphones was 5 to 8 times quieter
    /// than the video, and only the video was transcribed.
    var transcribedChannel: Int?

    /// A second consumer for the raw microphone buffers, such as diarization.
    ///
    /// Fanned out from the one capture rather than opening the microphone twice —
    /// two AVAudioEngines on one device fight over the format.
    var audioTap: (@Sendable (AVAudioPCMBuffer) -> Void)?

    /// The two callers that drive this engine.
    enum SessionOwner: String, Sendable {
        case dictation
        case meeting
        /// A Shortcuts action. Its own owner, so the hotkey, Escape and the menu bar
        /// never mistake a shortcut's recording for a dictation and stop or paste it.
        case shortcut
    }

    /// Posted on the main actor when capture stops by itself mid-session, such as when
    /// the input device changes. `object` is the engine; `userInfo["owner"]` is the
    /// `SessionOwner` whose session lost its audio.
    static let captureInterruptedNotification = Notification.Name("TranscriptionEngine.captureInterrupted")

    // MARK: - Audio Components

    private var audioCaptureHelper: AudioCaptureHelper?
    private var audioProcessingTask: Task<Void, Never>?

    // MARK: - Speech Components

    private var speechTranscriber: SpeechTranscriber?
    private var speechAnalyzer: SpeechAnalyzer?
    private var analyzerInputContinuation: AsyncStream<AnalyzerInput>.Continuation?
    private var recognitionTask: Task<Void, any Error>?

    /// Set when the results stream has ended on its own, so stopping can tell a
    /// drained stream from one still delivering.
    private var resultsEnded = false

    private var analyzerFormat: AVAudioFormat?

    /// Rare, and worth keeping: a dictation that goes wrong in a launched app leaves
    /// no other trace, because `print` reaches nobody outside Xcode.
    nonisolated static let log = Logger(subsystem: "com.indite.app", category: "Dictation")

    // MARK: - Configuration

    // MARK: - Initialization

    /// The one engine in the process.
    ///
    /// App Intents are built by the system and cannot be handed the app's own
    /// dependencies, so an intent that made its own engine opened a second microphone
    /// session the `isRecording` guard could not see. Everything that records goes
    /// through this instance, which is what makes that guard mean anything.
    static let shared = TranscriptionEngine()

    init() {}

    // MARK: - Public API

    /// Claim the engine before the caller is ready to record.
    ///
    /// Meeting mode loads its diarization models first, which takes seconds on a cold
    /// start. Without a claim the engine looks free for that whole stretch, and a
    /// dictation taken in the middle of it wins the race and leaves the meeting
    /// deleted before it began.
    ///
    /// Returns false when someone else already holds the engine.
    func reserve(owner: SessionOwner) -> Bool {
        guard phase == .idle else { return false }
        self.owner = owner
        reservedFor = owner
        phase = .starting
        return true
    }

    /// Who reserved the engine and has not yet started recording on that reservation.
    ///
    /// Spent by the first start that uses it. Without this, "starting, and owned by
    /// this caller" was the whole test, and a second start from the same owner arriving
    /// while the first was still building passed it too. The second tore down the
    /// first's half-built session, and the first then crashed on a format it expected
    /// to be there, or left a session nobody owned.
    private var reservedFor: SessionOwner?

    /// Start recording and transcribing audio
    /// - Parameters:
    ///   - vocabulary: Names and jargon the user listed. The transcriber ignores hints,
    ///     so these choose among its second guesses and fix spelling; see `Vocabulary`.
    ///   - inputDeviceUID: CoreAudio UID of the microphone, or "default".
    /// - Parameter publishesSpectrum: whether anything is going to draw the band. The
    ///   Fourier transform behind it runs on every buffer, and running it for a panel
    ///   nobody has switched on is work spent on a picture that is never drawn.
    /// - Parameter recording: Where to keep the audio the recognizer is fed, for a
    ///   dictation kept in Recent Dictations. The caller closes it once this session
    ///   has stopped.
    func startRecording(
        owner: SessionOwner = .dictation,
        vocabulary: [String] = [],
        inputDeviceUID: String = "default",
        publishesSpectrum: Bool = false,
        keepingAudioIn recording: DictationAudioWriter? = nil
    ) async throws {
        // Thrown rather than returned: a caller that silently "succeeds" here goes on to
        // set up its own UI for a session that does not exist, and only finds out when
        // the recording turns out to be empty.
        //
        // Already `.starting` under this owner is the one exception: that is a caller
        // that reserved the engine and has now finished getting ready.
        let heldByThisCaller = (phase == .starting && reservedFor == owner)
        reservedFor = nil
        if !heldByThisCaller {
            guard phase == .idle else {
                throw TranscriptionEngineError.busy(owner: self.owner?.rawValue ?? "another session")
            }
            self.owner = owner
            phase = .starting
        }



        // How long the key press waits before a word can be spoken. Everything below
        // runs before the microphone is open: the locale, the transcriber, the
        // analyzer, the asset check, the format negotiation.
        let startedAt = ContinuousClock.now

        // A previous start that threw part-way leaves an analyzer and a capture
        // helper alive with isRecording still false, which no stop path will ever
        // reach — both guard on isRecording. Clear that before building anything.
        teardownSession()

        error = nil
        currentTranscript = ""
        volatileText = ""
        timedSegments = []
        vocabularySegments = []
        screenTerms = []
        spectrum = []
        signal.withLock { $0 = nil }

        if let missing = await missingAuthorization() {
            release()
            throw missing
        }

        // Setup speech recognition first
        do {
            self.vocabulary = vocabulary.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            // Listens for listed words in dictations; a meeting's hour of audio is not
            // read this way.
            spotterSession = owner != .meeting && !self.vocabulary.isEmpty ? VocabularySpotter.shared.session() : nil
            try await setupSpeechRecognition()
        } catch {
            // Never leave a started analyzer behind. Releasing one while its input
            // task is still reading traps inside SpeechAnalyzer.analyzeSequence.
            teardownSession()
            release()
            throw error
        }

        // Start audio capture using non-MainActor helper
        let helper = AudioCaptureHelper()
        let audioStream: AsyncStream<AudioData>
        do {
            audioStream = try await helper.start(preferredDeviceUID: inputDeviceUID)
        } catch {
            await helper.stop()
            teardownSession()
            release()
            throw error
        }

        // Assigned only once capture is live: a helper stored before it succeeds
        // would be released by the next start, and its deinit blocks in
        // AVAudioEngine.stop() on whichever thread does the releasing.
        self.audioCaptureHelper = helper

        // The microphone's time to start is counted from here, where the capture is
        // live and the start sound plays. The one-second rules were measured on the
        // built-in microphone alone, so every other microphone gets the longer ones.
        #if os(macOS)
        // Resolved as the capture resolved it a moment ago: the chosen microphone, or
        // the system default when that is not connected.
        microphone = AudioDeviceCatalog.recordingDevice(forUID: inputDeviceUID)
        let isMeasured = microphone.map(AudioDeviceCatalog.isBuiltInMicrophone) == true
        let startAllowance = isMeasured ? MicrophoneSignal.quickStart : MicrophoneSignal.slowStart
        let silenceLimit = isMeasured ? MicrophoneSignal.limit : MicrophoneSignal.slowLimit
        #else
        let startAllowance = MicrophoneSignal.quickStart
        let silenceLimit = MicrophoneSignal.limit
        #endif
        signal.withLock {
            $0 = MicrophoneSignal(startedAt: .now, startAllowance: startAllowance, silenceLimit: silenceLimit)
        }

        // Start processing task to convert and feed audio to analyzer
        let analyzerContinuation = analyzerInputContinuation
        let targetFormat = analyzerFormat!

        let tap = audioTap
        let spotter = spotterSession
        spectrumWanted.withLock { $0 = publishesSpectrum }
        let spectrumWanted = self.spectrumWanted
        let transcribedChannel = self.transcribedChannel
        let audioArrived = self.audioArrived
        audioArrived.withLock { $0 = false }
        let signal = self.signal

        audioProcessingTask = Task.detached(priority: .userInitiated) { [weak self] in
            let converter = BufferConverter()
            // Built the first time the band is wanted, which may be mid-session.
            var spectrumAnalyzer: SpectrumAnalyzer?
            var bufferCount = 0
            // A meeting that records the call takes it out of the microphone, so a
            // call on loudspeakers is not transcribed twice.
            var echoCanceller: EchoCanceller?

            for await audioData in audioStream {
                bufferCount += 1
                if bufferCount == 1 { audioArrived.withLock { $0 = true } }

                // Judged on the microphone's own channel: a meeting recording a call
                // carries the call beside it, and the call is often silent.
                let peak = audioData.buffer.peak(channel: transcribedChannel)
                let frames = Int(audioData.buffer.frameLength)
                let sampleRate = audioData.buffer.format.sampleRate
                signal.withLock { $0?.take(peak: peak, frames: frames, sampleRate: sampleRate, at: .now) }

                // After the level check, which asks whether the microphone works at all,
                // and before anyone else hears it: the recording, the speaker separation
                // and the recognizer all get the microphone without the call.
                if transcribedChannel == 0, audioData.buffer.format.channelCount > 1, !audioData.buffer.format.isInterleaved,
                   let channels = audioData.buffer.floatChannelData {
                    if echoCanceller == nil { echoCanceller = EchoCanceller(sampleRate: sampleRate) }
                    echoCanceller?.process(microphone: channels[0], call: channels[1], count: frames)
                }

                // Hand the untouched buffer to any second consumer before conversion,
                // so diarization sees the same audio the transcriber does.
                tap?(audioData.buffer)

                // Handed over without waiting. Waiting made this loop keep pace with the
                // main thread, so a busy main thread backed buffers up here, and at stop
                // anything not drained in time was dropped from the transcript.
                if spectrumWanted.withLock({ $0 }), spectrumAnalyzer == nil {
                    spectrumAnalyzer = SpectrumAnalyzer(bandCount: TranscriptionEngine.spectrumBandCount)
                }
                if spectrumWanted.withLock({ $0 }), let bands = spectrumAnalyzer?.bands(from: audioData.buffer) {
                    Task { @MainActor in self?.applySpectrum(bands) }
                }

                do {
                    let source = transcribedChannel.flatMap { audioData.buffer.channel($0) } ?? audioData.buffer
                    let converted = try converter.convertBuffer(source, to: targetFormat)
                    spotter?.append(converted)
                    let input = AnalyzerInput(buffer: converted)
                    analyzerContinuation?.yield(input)
                    // The very audio the recognizer hears, so Transcribe Again hears it
                    // too. Written after the recognizer has it: the first write opens
                    // the file, which took 7.8 ms.
                    recording?.append(converted)
                } catch {
                    Self.log.error("conversion failed on buffer #\(bufferCount, privacy: .public): \(error, privacy: .public)")
                }
            }

            // The stream also ends when capture stops by itself, and then nobody has
            // asked for the session to end. Say so, or the rest of the recording is
            // silence that looks like listening.
            await MainActor.run { self?.captureEnded() }
        }

        phase = .recording
        let setup = ContinuousClock.now - startedAt
        let seconds = Double(setup.components.seconds) + Double(setup.components.attoseconds) / 1e18
        Self.log.notice("recording started for \(owner.rawValue, privacy: .public), ready in \(seconds, format: .fixed(precision: 3), privacy: .public)s")
    }

    /// Stop recording and return the final transcript
    @discardableResult
    func stopRecording(owner: SessionOwner = .dictation) async -> String {
        guard phase == .recording else {
            Log.dictation.notice("Not recording, ignoring stop request")
            return currentTranscript
        }

        // Refuse to end someone else's session: a dictation hotkey must not stop a
        // meeting that happens to be using the same engine.
        guard self.owner == owner else {
            Self.log.error("\(owner.rawValue, privacy: .public) tried to stop a \(self.owner?.rawValue ?? "none", privacy: .public) session")
            return currentTranscript
        }

        // Held, not released: nothing else may take the engine until this session has
        // finished handing back its words.
        phase = .stopping

        // How much of the transcript the recognizer had already confirmed when the key
        // came up. Text confirmed that early could be rewritten by the AI pass while
        // the user is still talking, so this number decides whether that is worth
        // building.
        let finalAtRelease = currentTranscript.count
        let heardAtRelease = currentTranscript.count + volatileText.count

        // Stop audio capture helper. This finishes the audio stream, so the task
        // below runs out of buffers on its own.
        let helper = audioCaptureHelper
        audioCaptureHelper = nil
        await helper?.stop()

        // Awaited rather than cancelled. An AsyncStream iterator throws away whatever
        // is still buffered when it is cancelled, and what is still buffered is
        // always the end of the sentence the user just spoke.
        let audioTask = audioProcessingTask
        if await !Self.bounded(2, { _ = await audioTask?.value }) {
            Self.log.error("audio did not drain in 2s — cancelling")
            audioProcessingTask?.cancel()
        }
        audioProcessingTask = nil

        // All the audio is in, so the spotter's last read can run while the recognizer
        // finishes.
        let spotStarted = ContinuousClock.now
        let spotting = spotterSession.map { session in
            Task { [terms = vocabulary + screenTerms] in await session.finish(terms: terms) }
        }
        spotterSession = nil

        // Finalize transcription

        analyzerInputContinuation?.finish()

        let analyzer = speechAnalyzer
        let finishedInTime = await Self.bounded(3) {
            do {
                try await analyzer?.finalizeAndFinishThroughEndOfInput()
            } catch {
                Self.log.error("finalize failed: \(error, privacy: .public)")
            }
        }

        if !finishedInTime {
            // Seen on recordings of a few tens of milliseconds: finalization simply
            // never returns. Waiting forever costs the whole engine.
            Self.log.error("finalize did not return in 3s — giving up on the tail")
            self.error = .transcriptionFailed("The recogniser did not finish.")
        }

        // Give the results loop a moment of the main actor, then end it. Never wait on
        // it to finish on its own.
        //
        // It is supposed to end when finalization does, and on a recording of a few
        // tens of milliseconds it does not: awaiting it hung here for good, the engine
        // stayed in `.stopping`, and the next press waited on a stop that never came —
        // which is what a hotkey looks like when it dies. Two attempts at bounding that
        // wait with a task group failed to fire at all, so the wait is gone rather than
        // wrapped in something else that might not work either.
        //
        // Finalization has already returned by this point, so whatever it produced is
        // queued and needs only a slice of the main actor to be taken up. That is the
        // difference from an earlier version that lost the end of every dictation: it
        // cancelled before finalizing, not after.
        //
        // The moment is at most 150 ms, and usually far less: the loop marks the stream
        // ended, and the wait stops there instead of sitting out the full length.
        let drainStarted = ContinuousClock.now
        while !resultsEnded, ContinuousClock.now - drainStarted < .milliseconds(150) {
            try? await Task.sleep(for: .milliseconds(5))
        }
        let drained = resultsEnded
        let drainTime = ContinuousClock.now - drainStarted
        recognitionTask?.cancel()

        // A cancelled loop only notices once another result arrives, and when none
        // does it waits for ever, holding the transcriber. Ending the analysis ends the
        // results stream, so the loop finishes now. Bounded like every other await
        // here. Only when the loop was cut off: a drained one has already finished.
        if !drained, let analyzer {
            _ = await Self.bounded(1) { await analyzer.cancelAndFinishNow() }
        }

        recognitionTask = nil
        teardownSession()

        // Append any remaining volatile text
        if !volatileText.isEmpty {
            currentTranscript += volatileText
            volatileText = ""
        }

        spectrum = []
        let drainMs = Int(drainTime / .milliseconds(1))
        if let spotting {
            let waitStarted = ContinuousClock.now
            let detections = await spotting.value
            let waited = Int((ContinuousClock.now - waitStarted) / .milliseconds(1))
            let took = Int((ContinuousClock.now - spotStarted) / .milliseconds(1))
            let segmentsText = vocabularySegments.map(\.text).joined()
            if currentTranscript.hasPrefix(segmentsText) {
                let tail = currentTranscript.dropFirst(segmentsText.count)
                let spotted = Vocabulary.applySpotted(detections, to: vocabularySegments, listed: vocabulary)
                currentTranscript = spotted.text + tail
                Self.log.notice("Spotter put in \(spotted.replaced, privacy: .public) listed words; its last read took \(took, privacy: .public) ms, \(waited, privacy: .public) ms of it after the recognizer finished")
            }
        }
        let spelled = Vocabulary.spell(currentTranscript, terms: vocabulary + screenTerms)
        if spelled != currentTranscript {
            Self.log.notice("Spelled listed words as listed")
            currentTranscript = spelled
        }
        Self.log.notice("recording stopped, delivering \(self.currentTranscript.count, privacy: .public) chars; \(finalAtRelease, privacy: .public) of \(heardAtRelease, privacy: .public) were final at release; results \(drained ? "drained" : "cut off", privacy: .public) after \(drainMs, privacy: .public) ms")

        // Released last. The wait on the spotter above gives up the main actor, and a
        // start taken in that gap would clear this session's transcript, segments and
        // screen names before they were put back together, so this stop would deliver
        // nothing.
        release()
        return currentTranscript
    }

    /// Results loops that have not yet exited, across every session so far.
    private nonisolated static let liveResultLoops = OSAllocatedUnfairLock(initialState: 0)

    /// How many bars the overlay's band has.
    nonisolated static let spectrumBandCount = 48

    /// Fold new band readings in, fast to rise and slower to fall.
    ///
    /// Same reason as the level: without it each bar chases the noise between
    /// syllables and the band looks like static rather than a voice.
    private func applySpectrum(_ reading: [Double]) {
        guard reading.count == Self.spectrumBandCount else { return }

        if spectrum.count != reading.count {
            spectrum = reading
            return
        }

        for index in reading.indices {
            let current = spectrum[index]
            let next = reading[index]
            spectrum[index] = next > current
                ? current + (next - current) * 0.85
                : current + (next - current) * 0.5
        }
    }

    /// Run `work`, giving up after `seconds`. False when it ran out of time.
    ///
    /// Every await in the stop path needs one. A dictation that ends short is a bad
    /// outcome; an engine stuck in `.stopping` refuses every recording after it,
    /// without a sound, until the app is relaunched — which is what a hung await here
    /// looks like from the outside: a hotkey that has died.
    ///
    /// Work that runs out of time is abandoned, not awaited; see `withDeadline`.
    private nonisolated static func bounded(
        _ seconds: Double,
        _ work: @escaping @Sendable () async -> Void
    ) async -> Bool {
        (try? await withDeadline(seconds: seconds) { await work() }) != nil
    }

    /// Note that capture ended by itself while a session was still recording.
    private func captureEnded() {
        guard phase == .recording, let owner else { return }
        Self.log.error("capture stopped by itself mid-session for \(owner.rawValue, privacy: .public)")
        error = .captureInterrupted
        NotificationCenter.default.post(
            name: Self.captureInterruptedNotification,
            object: self,
            userInfo: ["owner": owner]
        )
    }

    /// Hand the engine back.
    private func release() {
        self.owner = nil
        phase = .idle
    }

    /// Cancel recording without returning transcript
    func cancelRecording(owner: SessionOwner = .dictation) {
        guard phase == .starting || phase == .recording else { return }

        guard self.owner == owner else {
            Self.log.error("\(owner.rawValue, privacy: .public) tried to cancel a \(self.owner?.rawValue ?? "none", privacy: .public) session")
            return
        }

        Self.log.notice("recording cancelled")
        release()

        audioCaptureHelper?.stopSoon()
        audioCaptureHelper = nil
        audioProcessingTask?.cancel()
        audioProcessingTask = nil
        analyzerInputContinuation?.finish()
        teardownSession()

        currentTranscript = ""
        volatileText = ""
        spectrum = []
    }

    // MARK: - Authorization

    /// The permission that is missing, or nil when both are granted.
    ///
    /// Returned as the error for that permission, so the message names the setting
    /// the user has to change rather than blaming the microphone for both.
    private func missingAuthorization() async -> TranscriptionEngineError? {
        guard await checkMicrophoneAuthorization() else { return .microphoneNotAuthorized }
        guard await checkSpeechRecognitionAuthorization() else { return .speechRecognitionNotAuthorized }
        return nil
    }

    private func checkMicrophoneAuthorization() async -> Bool {
        let audioStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        Log.dictation.notice("Microphone auth status: \(audioStatus.rawValue, privacy: .public) (0=notDetermined, 1=restricted, 2=denied, 3=authorized)")

        switch audioStatus {
        case .authorized:
            Log.dictation.notice("Microphone already authorized")
            return true
        case .notDetermined:
            Log.dictation.notice("Requesting microphone access...")
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            Log.dictation.notice("Microphone access granted: \(granted, privacy: .public)")
            return granted
        case .denied, .restricted:
            Log.dictation.error("Microphone access denied or restricted")
            return false
        @unknown default:
            return false
        }
    }

    private func checkSpeechRecognitionAuthorization() async -> Bool {
        let status = SFSpeechRecognizer.authorizationStatus()

        switch status {
        case .authorized:
            return true
        case .notDetermined:
            // `@Sendable` keeps the reply off the main actor. macOS delivers it on a
            // background queue, and a closure written in this class would otherwise
            // inherit `@MainActor`, whose check stops the app the first time a user
            // answers the prompt.
            return await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { @Sendable status in
                    continuation.resume(returning: status == .authorized)
                }
            }
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    /// Request authorization proactively (call on app launch)
    func requestAuthorization() async -> Bool {
        await missingAuthorization() == nil
    }

    // MARK: - Speech Recognition Setup

    private func setupSpeechRecognition() async throws {
        Log.dictation.notice("Setting up speech recognition...")

        // Resolved before the transcriber is built, not after: a transcriber is bound to
        // the locale it is created with, so choosing one afterwards changes nothing.
        let locale = try await resolveSupportedLocale()

        // Create input stream for analyzer
        let (inputStream, inputContinuation) = AsyncStream<AnalyzerInput>.makeStream()
        self.analyzerInputContinuation = inputContinuation

        // Create transcriber
        speechTranscriber = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            // `.fastResults` is what puts words on the overlay while you are still
            // speaking. Without it the transcriber holds its unconfirmed text back and
            // the preview trails several seconds behind the voice.
            //
            // Second guesses only when there is a vocabulary to choose them by.
            reportingOptions: vocabulary.isEmpty
                ? [.volatileResults, .fastResults]
                : [.volatileResults, .fastResults, .alternativeTranscriptions],
            // Confidence tells the spotter which words the recognizer was unsure of.
            attributeOptions: vocabulary.isEmpty ? [.audioTimeRange] : [.audioTimeRange, .transcriptionConfidence]
        )

        guard let transcriber = speechTranscriber else {
            throw TranscriptionEngineError.setupFailed("Failed to create SpeechTranscriber")
        }

        // Create analyzer with transcriber
        //
        // Run at the priority of something the user is waiting on, because they are:
        // the words appear on the overlay as fast as this work is scheduled. Keeping
        // the model for the life of the process spares every dictation after the first
        // the cost of loading it again.
        speechAnalyzer = SpeechAnalyzer(
            modules: [transcriber],
            options: .init(priority: .userInitiated, modelRetention: .processLifetime)
        )

        // Ensure model is available
        try await ensureModelAvailable(transcriber: transcriber, locale: locale)

        // Get best audio format
        analyzerFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])

        guard analyzerFormat != nil else {
            throw TranscriptionEngineError.setupFailed("No compatible audio format")
        }

        // Start recognition task to process results
        resultsEnded = false

        // A results loop cancelled at stop ends only when another result arrives. If
        // none ever does, it lives on, holding its transcriber. Counted so the log can
        // show whether they pile up over days of uptime before anything is changed.
        let alive = Self.liveResultLoops.withLock { $0 += 1; return $0 }
        if alive > 1 {
            Self.log.notice("results loops alive, including this one: \(alive, privacy: .public)")
        }

        recognitionTask = Task { [weak self] in
            defer { Self.liveResultLoops.withLock { $0 -= 1 } }
            var resultCount = 0
            do {
                for try await result in transcriber.results {
                    // Check for cancellation
                    guard !Task.isCancelled else {
                        // The one line that says whether stopping threw words away: a
                        // stream that ended on its own never reaches this.
                        Self.log.error("recognition task cancelled after \(resultCount, privacy: .public) results — anything still queued was dropped")
                        break
                    }

                    let heard = String(result.text.characters)
                    resultCount += 1

                    // Update state on MainActor
                    // Read the run attributes off the actor, then hand over plain values.
                    let runs: [TimedTranscriptSegment] = result.isFinal
                        ? Self.timedRuns(from: result.text)
                        : []
                    let alternatives = result.isFinal ? result.alternatives.map { String($0.characters) } : []
                    let vocabularyRuns = result.isFinal ? Self.vocabularyRuns(from: result.text) : []

                    await MainActor.run {
                        guard let self = self else { return }
                        // A finished result may give way to the recognizer's second guess,
                        // when that holds a listed word the first guess lacks.
                        var text = heard
                        if result.isFinal, !self.vocabulary.isEmpty {
                            text = Vocabulary.choose(heard, alternatives: alternatives,
                                                     terms: self.vocabulary + self.screenTerms, keeping: self.vocabulary)
                            if text != heard {
                                Self.log.notice("Took the recognizer's second guess for a listed word")
                            }
                            self.vocabularySegments.append(Vocabulary.Segment(text: text, tookSecondGuess: text != heard, runs: vocabularyRuns))
                        }
                        if result.isFinal {
                            self.currentTranscript += text
                            self.volatileText = ""
                            if self.collectTimedSegments {
                                self.timedSegments.append(contentsOf: runs)
                            }
                        } else {
                            self.volatileText = text
                        }
                    }
                }
                // A cancelled loop belongs to a session already torn down; marking it
                // ended could cut short the wait for the session running now.
                if !Task.isCancelled {
                    await MainActor.run { self?.resultsEnded = true }
                }
            } catch {
                Self.log.error("recognition failed after \(resultCount, privacy: .public) results: \(error, privacy: .public)")
                await MainActor.run {
                    self?.error = .transcriptionFailed(error.localizedDescription)
                }
            }
        }

        // Start analyzer
        try await speechAnalyzer?.start(inputSequence: inputStream)
        Log.dictation.notice("Speech recognition setup complete")
    }

    /// Every run of a finished result, with its time and the recognizer's confidence
    /// where it has them. Untimed runs are kept too, so the text can be rebuilt whole.
    /// Transcribe Again reads its runs with this too.
    nonisolated static func vocabularyRuns(from text: AttributedString) -> [Vocabulary.Run] {
        text.runs.map { run in
            Vocabulary.Run(
                text: String(text[run.range].characters),
                start: run.audioTimeRange?.start.seconds,
                end: run.audioTimeRange?.end.seconds,
                confidence: run.transcriptionConfidence
            )
        }
    }

    /// Split a finalized result into runs carrying an audio time range.
    ///
    /// `attributeOptions: [.audioTimeRange]` makes the transcriber stamp each run with
    /// when it was spoken. That timestamp is what lets speaker attribution be real
    /// rather than a proportional guess at how the text divides up.
    nonisolated static func timedRuns(from text: AttributedString) -> [TimedTranscriptSegment] {
        var segments: [TimedTranscriptSegment] = []

        for run in text.runs {
            guard let range = run.audioTimeRange else { continue }
            let piece = String(text[run.range].characters)
            guard !piece.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }

            segments.append(TimedTranscriptSegment(
                text: piece,
                start: range.start.seconds,
                end: range.end.seconds
            ))
        }

        return segments
    }

    /// The Mac's language, as a locale this system can transcribe: the first of the
    /// person's preferred languages the recognizer supports, and US English when it
    /// supports none of them. Meetings and imports use it too.
    ///
    /// Read from `Locale.preferredLanguages`, not `Locale.current`: the app is written
    /// only in English, so `Locale.current` says English on a Mac set to German.
    ///
    /// Resolved once per run. Asking the system which locales it can transcribe takes
    /// tens of milliseconds, and the answer cannot change while the app is open — but
    /// it was being asked again on every single key press, before the microphone
    /// opened, while the user waited to speak.
    private static var cachedLocale: Locale?

    /// The language dictations are transcribed in, once it has been resolved.
    static var language: Locale.Language? { cachedLocale?.language }

    func resolveSupportedLocale() async throws -> Locale {
        if let cached = Self.cachedLocale { return cached }

        let supported = await SpeechTranscriber.supportedLocales
        func available(_ language: Locale.LanguageCode?, _ region: Locale.Region?) -> Locale? {
            supported.first { $0.language.languageCode == language && $0.region == region }
        }

        for identifier in Locale.preferredLanguages + ["en-US"] {
            let language = Locale.Language(identifier: identifier)
            var match = available(language.languageCode, language.region)
            // The language's own country when the Mac's region is another: German set
            // up in the United States is de-DE, where the recognizer's nearest match
            // would be de-AT, and plain English is en-US rather than en-CA. Not for a
            // region made of countries: Latin American Spanish is better served by the
            // recognizer's nearest match, es-MX, than by the language's home, es-ES.
            if match == nil, language.region?.subRegions.isEmpty ?? true {
                let home = Locale.Language(
                    components: .init(languageCode: language.languageCode, script: nil, region: nil)
                ).maximalIdentifier
                match = available(language.languageCode, Locale.Language(identifier: home).region)
            }
            if match == nil {
                match = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: identifier))
            }
            if let match {
                Self.cachedLocale = match
                return match
            }
        }

        throw TranscriptionEngineError.localeNotSupported
    }

    /// Whether the model has already been found and the locale reserved this run.
    private static var assetsReady = false

    private func ensureModelAvailable(transcriber: SpeechTranscriber, locale: Locale) async throws {
        // Both questions below are answered by the system and neither answer changes
        // while the app runs, so they are asked once rather than on every key press.
        // A model that needs downloading still downloads, and only the first recording
        // waits for it.
        if Self.assetsReady { return }

        if let downloader = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            Log.dictation.notice("Downloading speech model...")
            try await downloader.downloadAndInstall()
        }

        let reservedLocales = await AssetInventory.reservedLocales
        if !reservedLocales.contains(where: { $0.identifier(.bcp47) == locale.identifier(.bcp47) }) {
            try await AssetInventory.reserve(locale: locale)
        }

        Self.assetsReady = true
        Log.dictation.notice("Using locale: \(locale.identifier, privacy: .public)")
    }

    /// Do the once-per-run work before the user asks for it.
    ///
    /// Called at launch so even the first dictation opens its microphone without
    /// waiting for the locale list and the asset inventory.
    func prepare() async {
        guard let locale = try? await resolveSupportedLocale() else { return }
        let transcriber = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [.volatileResults, .fastResults],
            attributeOptions: [.audioTimeRange]
        )
        try? await ensureModelAvailable(transcriber: transcriber, locale: locale)
        Log.dictation.notice("speech stack ready")
    }

    // MARK: - Cleanup

    /// Release everything a recording session owns, whether or not one is running.
    ///
    /// Safe to call at any point, including on a session that was never finished.
    /// Order matters: the input stream is finished and the recognition task cancelled
    /// *before* the analyzer is released. Dropping an analyzer whose input task is
    /// still reading traps inside `SpeechAnalyzer.analyzeSequence`.
    private func teardownSession() {
        // Stopped explicitly rather than left to deinit: AVAudioEngine.stop() blocks,
        // and deinit runs on whichever thread happens to drop the last reference.
        // Handed to the capture queue, which keeps it off the main thread.
        audioCaptureHelper?.stopSoon()
        audioCaptureHelper = nil

        audioProcessingTask?.cancel()
        audioProcessingTask = nil

        analyzerInputContinuation?.finish()
        analyzerInputContinuation = nil

        recognitionTask?.cancel()
        recognitionTask = nil

        spotterSession = nil

        speechTranscriber = nil
        speechAnalyzer = nil
        analyzerFormat = nil
    }
}

// MARK: - Errors

enum TranscriptionEngineError: Error, LocalizedError {
    case microphoneNotAuthorized
    case speechRecognitionNotAuthorized
    case setupFailed(String)
    case transcriptionFailed(String)
    case localeNotSupported
    case busy(owner: String)
    case captureInterrupted

    var errorDescription: String? {
        switch self {
        case .microphoneNotAuthorized:
            return "Microphone access not authorized. Allow Indite in System Settings → Privacy & Security → Microphone."
        case .speechRecognitionNotAuthorized:
            return "Speech Recognition access not authorized. Allow Indite in System Settings → Privacy & Security → Speech Recognition."
        case .setupFailed(let reason):
            return "Setup failed: \(reason)"
        case .transcriptionFailed(let reason):
            return "Transcription failed: \(reason)"
        case .localeNotSupported:
            return "No supported language locale found"
        case .busy(let owner):
            return "Already recording for \(owner)"
        case .captureInterrupted:
            return "The microphone changed mid-recording, so recording stopped there."
        }
    }
}
