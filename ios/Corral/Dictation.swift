import AVFoundation
import Observation
import Speech
import SwiftUI

/// Where the sound comes from: the microphone, recorded speech in tests.
nonisolated protocol SoundSource: Sendable {
    /// The stream ends when something else takes the microphone. `level`: 0...1, for each piece.
    func start(_ run: UUID, level: @escaping @MainActor @Sendable (Double) -> Void) async throws -> AsyncStream<Sound>
    /// Only that run: another may have begun meanwhile.
    func stop(_ run: UUID) async
}

/// Speech to text for the message field, on this iPhone only. The words go in at the caret, to check
/// before sending; pauses and typing don't end it.
@Observable
final class Dictation {
    /// `asking`: permission sheets are up (the scene goes inactive meanwhile). `loading`: a language's
    /// model is downloaded, once.
    enum Phase: Equatable { case idle, asking, loading(Double), listening, finishing }
    struct Problem: Error {
        let message: String
        /// Fixed in the Settings app (permissions).
        var inSettings = false
        /// About the language: another may work.
        var isLanguage = false
    }
    private(set) var phase = Phase.idle {
        didSet { if (phase == .listening) != (oldValue == .listening) { UIApplication.shared.isIdleTimerDisabled = phase == .listening } }
    }
    /// How loud it is, 0...1.
    private(set) var level = 0.0
    var problem: Problem?
    /// The language spoken, as `de-DE`; remembered.
    private(set) var language = ""
    /// The ones to switch between with a tap.
    private(set) var languages: [String] = []

    /// Nobody speaks for this long: it ends.
    static let silence: Duration = .seconds(60)
    /// The last word is often still being said when the button is tapped.
    static let tail: Duration = .milliseconds(250)
    /// The last words get this long.
    static let patience: Duration = .seconds(5)

    @ObservationIgnored private let source: any SoundSource
    @ObservationIgnored private let find: (String) async -> (any Recognizer)?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let allowed: () async -> Bool
    @ObservationIgnored private var heard = DictatedText()
    @ObservationIgnored private var onText: (String, Int) -> Void = { _, _ in }
    @ObservationIgnored private var work: Task<Void, Never>?
    /// Ends a run that hears nothing, or one whose last words don't come.
    @ObservationIgnored private var timeout: Task<Void, Never>?
    /// nil when it ended: its late results are dropped.
    @ObservationIgnored private var run: UUID?
    /// Heard while the user selects or composes something: written after that.
    @ObservationIgnored private var held: [(words: String, done: Bool)] = []
    @ObservationIgnored private var isBusy = false

    /// Cheap: SwiftUI makes one each time the field's view is made.
    init() {
        defaults = .standard
        #if targetEnvironment(simulator)
        // No recognizer there, and its microphone is the Mac's.
        let made = ScriptedSpeech()
        (source, find, allowed) = (made, { _ in made }, { true })
        #else
        (source, find, allowed) = (Microphone.shared, { await SpeechModel.find($0) }, Microphone.allowed)
        #endif
    }

    init(source: any SoundSource, defaults: UserDefaults, find: @escaping (String) async -> (any Recognizer)?, allowed: @escaping () async -> Bool) {
        self.source = source
        self.find = find
        self.defaults = defaults
        self.allowed = allowed
    }

    private static let key = "dictationLanguage"

    /// `picked`: before it is remembered, which it is once it works.
    private func findLanguages(_ picked: String? = nil) {
        let own = Locale.preferredLanguages, keyboards = UITextInputMode.activeInputModes.compactMap(\.primaryLanguage)
        (language, languages) = DictationLanguage.shown(chosen: picked ?? defaults.string(forKey: Self.key), own: DictationLanguage.offered(own + keyboards))
    }

    /// Words go into `text` at `caret` (its end if nil); `onText` gets the text and the caret after them.
    func start(in text: String, caret: Int?, onText: @escaping (String, Int) -> Void) {
        guard phase == .idle else { return }
        heard = DictatedText(text, caret: caret)
        self.onText = onText
        findLanguages()
        listen()
    }

    /// The user changed the text or moved the caret: the next words go there. `busy`: something is selected or
    /// being composed, which new words would break.
    func edited(_ text: String, caret: Int, busy: Bool = false) {
        guard phase != .idle else { return }
        heard.edited(text, caret: caret)
        isBusy = busy
        if !busy { write() }
    }

    /// While listening it goes on in the new language; after a language that didn't work it starts again.
    func speak(_ new: String) {
        guard phase != .finishing, new != language || phase == .idle else { return }
        if phase != .idle { end() }
        findLanguages(new)
        heard.restart()
        listen()
    }

    private func listen() {
        let current = UUID()
        run = current
        phase = .asking
        work = Task { [weak self, source, find, allowed, language] in
            do {
                guard await allowed() else {
                    throw Problem(message: "Turn on Microphone and Speech Recognition for Corral in Settings.", inSettings: true)
                }
                guard let found = await find(language) else {
                    throw Problem(message: "\(DictationLanguage.name(language)) can’t be dictated on this iPhone.", isLanguage: true)
                }
                let model: any Recognizer
                do {
                    model = try await found.loaded { if self?.run == current { self?.phase = .loading($0) } }
                } catch {
                    throw Problem(message: "\(DictationLanguage.name(language)) has to be downloaded once. Check the connection and try again.", isLanguage: true)
                }
                guard let self, self.run == current else { return }
                self.defaults.set(language, forKey: Self.key)
                // Before the recognizer is ready: nothing said meanwhile is lost.
                let sound = try await source.start(current) { [weak self] in if self?.run == current { self?.level = $0 } }
                guard self.run == current else { return await source.stop(current) }
                self.phase = .listening
                self.expect(within: Self.silence) { $0.stop() }
                try await model.hear(Sound.watch(sound) { [weak self] in if self?.run == current { self?.finish() } }) { [weak self] words, done in
                    if let self, self.run == current { self.take(words, done) }
                }
                if self.run == current { self.end() }
            } catch {
                guard let self, self.run == current else { return }
                self.end()
                self.problem = error as? Problem ?? Problem(message: "Dictation stopped. Try again.")
            }
        }
    }

    private func take(_ words: String, _ done: Bool) {
        if phase == .listening { expect(within: Self.silence) { $0.stop() } }
        // Only the newest of a sentence counts.
        if held.last?.done == false { held.removeLast() }
        held.append((words, done))
        if !isBusy { write() }
    }

    private func write() {
        let was = heard.text
        for h in held { heard.hear(h.words, done: h.done) }
        held = []
        if heard.text != was { onText(heard.text, heard.caret) }
    }

    private func expect(within limit: Duration, _ otherwise: @escaping (Dictation) -> Void) {
        timeout?.cancel()
        timeout = Task { [weak self] in
            try? await Task.sleep(for: limit)
            if let self, !Task.isCancelled { otherwise(self) }
        }
    }

    /// Stops listening; the last words still arrive (briefly `finishing`), also when the field is gone by then.
    func stop() {
        if phase == .finishing { return }
        guard phase == .listening, let current = run else { return cancel() }
        finish()
        Task { [source, work] in
            try? await Task.sleep(for: Self.tail)
            await source.stop(current)
            await work?.value
        }
    }

    /// No more sound comes.
    private func finish() {
        guard phase == .listening else { return }
        phase = .finishing
        level = 0
        expect(within: Self.patience) { $0.cancel() }
    }

    /// Ends at once; what is on screen stays.
    func cancel() {
        if phase != .idle { end() }
    }

    private func end() {
        // Said before the end: it is written, whatever is selected.
        write()
        isBusy = false
        let ended = run
        run = nil
        work?.cancel()
        work = nil
        timeout?.cancel()
        timeout = nil
        level = 0
        phase = .idle
        if let ended { Task { [source] in await source.stop(ended) } }
    }
}

/// The iPhone's microphone, one for the app. An actor: starting it takes a moment, and that isn't the main thread's.
actor Microphone: SoundSource {
    static let shared = Microphone()
    private var run: UUID?
    private var engine: AVAudioEngine?
    private var out: AsyncStream<Sound>.Continuation?
    private var observers: [any NSObjectProtocol] = []
    /// Another headset or sample rate: goes on with that, but not for ever.
    private var changes = 0
    private static let maxChanges = 5

    static func allowed() async -> Bool {
        let speech = await withCheckedContinuation { c in
            SFSpeechRecognizer.requestAuthorization { @Sendable in c.resume(returning: $0) }
        }
        guard speech == .authorized else { return false }
        return await AVAudioApplication.requestRecordPermission()
    }

    func start(_ run: UUID, level: @escaping @MainActor @Sendable (Double) -> Void) throws -> AsyncStream<Sound> {
        end()
        self.run = run
        changes = 0
        let session = AVAudioSession.sharedInstance(), engine = AVAudioEngine()
        let (stream, out) = AsyncStream<Sound>.makeStream()
        do {
            try session.setCategory(.record, mode: .default, options: .duckOthers)
            try session.setActive(true)
            (self.engine, self.out) = (engine, out)
            try listen(engine, out, level)
        } catch {
            end()
            throw error as? Dictation.Problem ?? Dictation.Problem(message: "The microphone couldn’t start.")
        }
        // A call or Siri: the run ends with what was heard.
        let center = NotificationCenter.default
        observers = [center.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: nil) { @Sendable note in
            // An interruption's end comes as a notification too.
            let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            if type == nil || type == AVAudioSession.InterruptionType.began.rawValue { out.finish() }
        }, center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { @Sendable [weak self] _ in
            Task { await self?.changed(run, level) }
        }]
        return stream
    }

    private func listen(_ engine: AVAudioEngine, _ out: AsyncStream<Sound>.Continuation, _ level: @escaping @MainActor @Sendable (Double) -> Void) throws {
        let input = engine.inputNode, format = input.outputFormat(forBus: 0)
        // installTap throws an exception on a format without channels.
        guard format.channelCount > 0, format.sampleRate > 0 else { throw Dictation.Problem(message: "No microphone is available.") }
        // nil: the bus's own format, whatever it is by now.
        input.installTap(onBus: 0, bufferSize: 2048, format: nil) { @Sendable buffer, _ in
            out.yield(Sound(buffer: buffer))
            let now = Self.level(buffer)
            Task { @MainActor in level(now) }
        }
        engine.prepare()
        try engine.start()
    }

    private func changed(_ run: UUID, _ level: @escaping @MainActor @Sendable (Double) -> Void) {
        guard run == self.run, let engine, let out, !engine.isRunning else { return }
        changes += 1
        engine.inputNode.removeTap(onBus: 0)
        guard changes <= Self.maxChanges, (try? listen(engine, out, level)) != nil else { return out.finish() }
    }

    func stop(_ run: UUID) {
        if run == self.run { end() }
    }

    private func end() {
        guard run != nil else { return }
        run = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        out?.finish()
        out = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// Speech is roughly between -50 and -10 dB.
    private static func level(_ b: AVAudioPCMBuffer) -> Double {
        guard let samples = b.floatChannelData?[0], b.frameLength > 0 else { return 0 }
        var sum: Float = 0
        for i in 0..<Int(b.frameLength) { sum += samples[i] * samples[i] }
        let db = 10 * log10(Double(sum) / Double(b.frameLength) + 1e-9)
        return min(max((db + 50) / 40, 0), 1)
    }
}

/// Above the field while dictating: the language, one tap to change it, or how far its download is.
struct DictationBar: View {
    let dictation: Dictation
    @State private var all: [String] = []

    var body: some View {
        HStack(spacing: 6) {
            ForEach(dictation.languages, id: \.self) { id in
                Button { dictation.speak(id) } label: {
                    Text(DictationLanguage.code(id)).foregroundStyle(id == dictation.language ? Color.white : .primary)
                }
                .buttonStyle(.glass(id == dictation.language ? .regular.tint(Theme.accentFill) : .regular))
                .accessibilityLabel(DictationLanguage.name(id))
                .accessibilityAddTraits(id == dictation.language ? .isSelected : [])
            }
            Menu {
                ForEach(all, id: \.self) { id in Button(DictationLanguage.name(id)) { dictation.speak(id) } }
            } label: {
                Image(systemName: "ellipsis").frame(minHeight: 18)
            }
            .buttonStyle(.glass)
            .accessibilityLabel("Other Languages")
            if case .loading(let part) = dictation.phase {
                ProgressView(value: part) { Text("Downloading \(DictationLanguage.name(dictation.language)) once") }
                    .font(.caption)
                    .padding(.leading, 6)
            }
            Spacer(minLength: 0)
        }
        .font(.system(.subheadline, design: .rounded).weight(.semibold))
        .foregroundStyle(Color.primary)
        .padding(.horizontal, 12)
        .task {
            all = await SpeechModel.languages().sorted { DictationLanguage.name($0).localizedCompare(DictationLanguage.name($1)) == .orderedAscending }
        }
    }
}

extension View {
    func dictationProblem(_ dictation: Dictation) -> some View {
        alert("Can’t Dictate", isPresented: Binding(get: { dictation.problem != nil }, set: { if !$0 { dictation.problem = nil } })) {
            if dictation.problem?.inSettings == true {
                Button("Open Settings") { UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!) }
            }
            if dictation.problem?.isLanguage == true {
                ForEach(dictation.languages.filter { $0 != dictation.language }, id: \.self) { id in
                    Button("Use \(DictationLanguage.name(id))") { dictation.speak(id) }
                }
            }
            Button("OK", role: .cancel) {}
        } message: {
            Text(dictation.problem?.message ?? "")
        }
    }
}
