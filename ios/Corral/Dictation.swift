import AVFoundation
import Observation
import Speech

/// All that was said in a run. After a pause Speech begins its text anew: what it had until then stays.
struct Transcript: Equatable {
    private(set) var settled = ""
    private var current = ""
    private var paused = false

    var text: String { [settled, current].filter { !$0.isEmpty }.joined(separator: " ") }

    /// `ended`: Speech is done with these words, a pause came.
    mutating func take(_ new: String, ended: Bool) {
        let new = new.trimmingCharacters(in: .whitespacesAndNewlines)
        // The last result can be empty.
        guard !new.isEmpty else { return paused = paused || ended }
        let was = Self.words(current), now = Self.words(new), all = Self.words(text)
        if !settled.isEmpty, now.count >= all.count, now.starts(with: Self.words(settled)) {
            // All of it once more.
            settled = ""
        } else if !was.isEmpty, !now.starts(with: was), paused || Self.isAnew(now, was) {
            settled = text
        }
        current = new
        paused = ended
    }

    /// Words get corrected while they come in, but most of them don't go.
    private static func isAnew(_ now: [String], _ was: [String]) -> Bool { was.count >= 3 && now.count * 2 <= was.count && now.first != was.first }

    private static func words(_ s: String) -> [String] {
        s.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }
}

/// Speech to text for the message field, on device where the phone supports it. The text lands in the
/// field to check before sending; Speech ends a run itself after a long pause.
@Observable
final class Dictation {
    /// `asking`: permission sheets are up (the scene goes inactive meanwhile).
    enum Phase { case idle, asking, listening, finishing }
    struct Problem {
        let message: String
        /// Fixed in the Settings app (permissions).
        var inSettings = false
    }
    private(set) var phase = Phase.idle
    var problem: Problem?

    @ObservationIgnored private var recognizer: SFSpeechRecognizer?
    @ObservationIgnored private var audio: AVAudioEngine?
    @ObservationIgnored private var request: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var task: SFSpeechRecognitionTask?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var activated = false
    /// Bumped when a run ends: its late results are dropped.
    @ObservationIgnored private var run = 0
    @ObservationIgnored private var finishing: Task<Void, Never>?

    /// `onText` gets the whole transcript so far, each time it changes.
    func start(onText: @escaping @MainActor @Sendable (String) -> Void) async {
        guard phase == .idle else { return }
        run += 1
        let current = run
        phase = .asking
        let allowed = await Self.allowed()
        // Cancelled while the permission sheets were up.
        guard current == run else { return }
        guard allowed else {
            return fail(Problem(message: "Turn on Microphone and Speech Recognition for Corral in Settings.", inSettings: true))
        }
        guard let recognizer = SFSpeechRecognizer(), recognizer.isAvailable else {
            return fail(Problem(message: "Speech recognition isn’t available right now."))
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement, options: .duckOthers)
            try session.setActive(true)
            activated = true
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            request.addsPunctuation = true
            request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
            let audio = AVAudioEngine()
            self.recognizer = recognizer
            self.audio = audio
            self.request = request
            guard try Self.listen(audio, into: Box(request)) else {
                return fail(Problem(message: "No microphone is available."))
            }
            var said = Transcript()
            task = Self.recognize(recognizer, Box(request)) { [weak self] text, paused, done in
                guard let self, self.run == current else { return }
                if let text {
                    said.take(text, ended: paused)
                    if !said.text.isEmpty { onText(said.text) }
                }
                if done { self.end() }
            }
            // A call, Siri or a new headset stops the engine: end the run with what was heard.
            let stopper: @Sendable (Notification) -> Void = { [weak self] note in
                // An interruption's end comes as a notification too.
                if let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt, type != AVAudioSession.InterruptionType.began.rawValue { return }
                MainActor.assumeIsolated { if self?.run == current { self?.stop() } }
            }
            let center = NotificationCenter.default
            observers = [center.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main, using: stopper),
                         center.addObserver(forName: .AVAudioEngineConfigurationChange, object: audio, queue: .main, using: stopper)]
            phase = .listening
        } catch {
            fail(Problem(message: "The microphone couldn’t start."))
        }
    }

    /// Stops listening; the last words still arrive (briefly `finishing`).
    func stop() {
        if phase == .finishing { return }
        guard phase == .listening else { return cancel() }
        stopAudio()
        request?.endAudio()
        phase = .finishing
        let current = run
        finishing = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, self.run == current else { return }
            self.end()
        }
    }

    /// Ends at once, dropping what's still on its way (leaving the session, typing over it).
    func cancel() {
        if phase != .idle { end() }
    }

    private func end() {
        run += 1
        stopAudio()
        task?.cancel()
        task = nil
        request = nil
        recognizer = nil
        finishing?.cancel()
        finishing = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        if activated {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            activated = false
        }
        phase = .idle
    }

    private func fail(_ p: Problem) {
        end()
        problem = p
    }

    private func stopAudio() {
        guard let audio else { return }
        audio.stop()
        audio.inputNode.removeTap(onBus: 0)
        self.audio = nil
    }

    /// The request's append and endAudio may be called from any thread.
    nonisolated private struct Box<T>: @unchecked Sendable { let value: T; init(_ v: T) { value = v } }

    nonisolated private static func allowed() async -> Bool {
        let speech = await withCheckedContinuation { c in
            SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) }
        }
        guard speech == .authorized else { return false }
        return await AVAudioApplication.requestRecordPermission()
    }

    /// Nonisolated: the tap runs on the audio thread. False without an input (installTap would throw
    /// an exception on a format with no channels).
    nonisolated private static func listen(_ audio: AVAudioEngine, into request: Box<SFSpeechAudioBufferRecognitionRequest>) throws -> Bool {
        let input = audio.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else { return false }
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.value.append(buffer)
        }
        audio.prepare()
        try audio.start()
        return true
    }

    nonisolated private static func recognize(_ recognizer: SFSpeechRecognizer, _ request: Box<SFSpeechAudioBufferRecognitionRequest>,
                                              update: @escaping @MainActor @Sendable (_ text: String?, _ paused: Bool, _ done: Bool) -> Void) -> SFSpeechRecognitionTask {
        recognizer.recognitionTask(with: request.value) { result, error in
            let text = result?.bestTranscription.formattedString
            // Comes with the last words before a pause.
            let paused = result?.speechRecognitionMetadata != nil
            let done = error != nil || result?.isFinal == true
            DispatchQueue.main.async { MainActor.assumeIsolated { update(text, paused, done) } }
        }
    }
}
