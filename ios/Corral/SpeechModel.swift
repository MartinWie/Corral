import AVFoundation
import Speech

/// Dictated words going into a text someone may be typing in meanwhile. Offsets are UTF-16, as the field's.
struct DictatedText: Equatable {
    private(set) var text: String
    /// Where the next words go.
    var caret: Int { open.upperBound }
    /// The sentence being spoken: replaced each time more of it is heard.
    private var open: Range<Int>
    /// All of that sentence, as last heard.
    private var sentence = ""
    /// What of it was on screen when the user changed something: that stays as it is.
    private var kept = ""

    init(_ text: String = "", caret: Int? = nil) {
        self.text = text
        let at = Self.clamp(caret ?? text.utf16.count, text)
        open = at..<at
    }

    /// The sentence as heard so far. `done`: it won't change any more.
    mutating func hear(_ words: String, done: Bool) {
        sentence = words
        var new = words, rest = ""
        if !kept.isEmpty { (new, rest) = Self.after(kept, in: words) }
        new = new.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let s = text as NSString
        let before = s.substring(to: open.lowerBound), after = s.substring(from: open.upperBound)
        if let first = new.first, let end = new.last {
            if let last = before.last, Self.isGap(last, first) { new = " " + new }
            if let next = after.first, Self.isGap(end, next) { new += " " }
        }
        text = before + new + after
        open = open.lowerBound..<open.lowerBound + new.utf16.count
        guard done else { return }
        open = open.upperBound..<open.upperBound
        (sentence, kept) = ("", rest)
    }

    /// The user typed, pasted or put the caret elsewhere.
    mutating func edited(_ new: String, caret: Int) {
        guard new != text || caret != self.caret else { return }
        text = new
        let at = Self.clamp(caret, new)
        open = at..<at
        if !sentence.isEmpty { (kept, sentence) = (sentence, "") }
    }

    /// Another recognizer goes on from here: it knows nothing of the open sentence.
    mutating func restart() {
        open = open.upperBound..<open.upperBound
        (sentence, kept) = ("", "")
    }

    /// What `words` say beyond `kept`. The recognizer corrects words and joins them ("log in", "login"), so it is
    /// where the letters fit best. `rest`: what of `kept` is still to come, when the sentence ended before it.
    static func after(_ kept: String, in words: String) -> (new: String, rest: String) {
        func letters(_ s: String) -> [(at: String.Index, c: Character)] {
            s.indices.filter { s[$0].isLetter || s[$0].isNumber }.map { ($0, Character(s[$0].lowercased().first.map(String.init) ?? " ")) }
        }
        let old = letters(kept), all = letters(words), new = Array(all.prefix(old.count + 60))
        guard !old.isEmpty, !new.isEmpty else { return old.isEmpty ? (words, "") : ("", kept) }
        // Edit distance; the last row: all of `old` against each beginning of `new`, `ends`: all of `new` against each of `old`.
        var row = Array(0...new.count), ends = [new.count]
        for (i, o) in old.enumerated() {
            var above = row[0]
            row[0] = i + 1
            for (j, n) in new.enumerated() {
                let next = min(above + (o.c == n.c ? 0 : 1), row[j] + 1, row[j + 1] + 1)
                above = row[j + 1]
                row[j + 1] = next
            }
            ends.append(row[new.count])
        }
        let fit = row.min()!, short = ends.min()!
        if short < fit { return ("", String(kept[old[ends.lastIndex(of: short)!].at...])) }
        let n = row.lastIndex(of: fit)!
        guard n > 0 else { return (words, "") }
        guard n < all.count else { return ("", "") }
        // Whole words: the nearer end of the one it is in.
        var cut = all[n].at
        if words.index(after: all[n - 1].at) == cut, !isUnspaced(words[cut]) {
            let start = words[..<cut].lastIndex { $0.isWhitespace }.map(words.index(after:)) ?? words.startIndex
            let end = words[cut...].firstIndex { $0.isWhitespace } ?? words.endIndex
            cut = words.distance(from: start, to: cut) * 2 >= words.distance(from: start, to: end) ? end : start
        } else {
            // Punctuation after the last word belongs to it.
            cut = words[words.index(after: all[n - 1].at)..<cut].firstIndex { !closes($0) } ?? cut
        }
        return (String(words[cut...]), "")
    }

    private static func isGap(_ a: Character, _ b: Character) -> Bool {
        !a.isWhitespace && !b.isWhitespace && !closes(b) && !"([{".contains(a) && !(isUnspaced(a) || isUnspaced(b))
    }

    private static func closes(_ c: Character) -> Bool { ".,;:!?…)]}。、！？".contains(c) }

    /// Japanese, Chinese and Thai put no spaces between words.
    private static func isUnspaced(_ c: Character) -> Bool {
        guard let u = c.unicodeScalars.first else { return false }
        return u.properties.isIdeographic || (0x3000...0x30FF).contains(u.value) || (0x0E00...0x0E7F).contains(u.value)
    }

    /// Never inside a character.
    private static func clamp(_ at: Int, _ s: String) -> Int {
        let n = s.utf16.count
        guard at > 0, at < n else { return min(max(at, 0), n) }
        return (s as NSString).rangeOfComposedCharacterSequence(at: at).location
    }
}

enum DictationLanguage {
    /// The iPhone's languages, then its keyboards', one region each.
    static func offered(_ ids: [String]) -> [String] {
        var seen: Set<String> = []
        return ids.filter {
            // Keyboards include "emoji".
            guard let l = Locale(identifier: $0).language.languageCode, l.isISOLanguage else { return false }
            return seen.insert(l.identifier).inserted
        }
    }

    /// The language to start with, and up to three to switch between; their order stays when one is chosen.
    static func shown(chosen: String?, own: [String]) -> (language: String, all: [String]) {
        guard let language = chosen ?? own.first else { return ("en-US", ["en-US"]) }
        // English too: it works on every iPhone.
        let own = own.count > 1 || own.contains { code($0) == "EN" } ? own : own + ["en-US"]
        var all = Array(own.prefix(3))
        if let i = all.firstIndex(where: { code($0) == code(language) }) {
            all[i] = language
        } else {
            all = all.prefix(2) + [language]
        }
        return (language, all)
    }

    static func code(_ id: String) -> String {
        (Locale(identifier: id).language.languageCode?.identifier ?? id).uppercased()
    }

    static func name(_ id: String) -> String {
        Locale.current.localizedString(forIdentifier: id) ?? id
    }
}

/// A piece of recorded sound, handed from the audio thread to the recognizer and not touched after.
nonisolated struct Sound: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer

    /// The same sound; `ended` when it ends by itself or is stopped.
    static func watch(_ sound: AsyncStream<Sound>, ended: @escaping @MainActor @Sendable () -> Void) -> AsyncStream<Sound> {
        let (same, out) = AsyncStream<Sound>.makeStream()
        let pass = Task {
            for await s in sound { out.yield(s) }
            out.finish()
            if !Task.isCancelled { await ended() }
        }
        out.onTermination = { if case .cancelled = $0 { pass.cancel() } }
        return same
    }
}

/// What turns sound into words; tests bring their own (the simulator has none).
nonisolated protocol Recognizer: Sendable {
    /// Ready to use: a language's model is downloaded once.
    func loaded(_ progress: @escaping @MainActor @Sendable (Double) -> Void) async throws -> any Recognizer
    /// Hears `sound` until it ends; `take` gets each sentence as it grows, then once as done.
    func hear(_ sound: AsyncStream<Sound>, _ take: @escaping @MainActor @Sendable (_ words: String, _ done: Bool) -> Void) async throws
}

/// Apple's recognizers, both on the device: the newer one ends each sentence at a pause and knows more
/// words, the older one runs on every iPhone and knows more languages.
nonisolated enum SpeechModel: Recognizer {
    case speech(SpeechTranscriber)
    case dictation(DictationTranscriber)

    static func find(_ language: String) async -> SpeechModel? {
        let wanted = Locale(identifier: language)
        if SpeechTranscriber.isAvailable, let l = await SpeechTranscriber.supportedLocale(equivalentTo: wanted) {
            return .speech(SpeechTranscriber(locale: l, transcriptionOptions: [], reportingOptions: [.volatileResults, .fastResults], attributeOptions: []))
        }
        return await older(wanted)
    }

    private static func older(_ wanted: Locale) async -> SpeechModel? {
        guard let l = await DictationTranscriber.supportedLocale(equivalentTo: wanted) else { return nil }
        return .dictation(DictationTranscriber(locale: l, contentHints: [], transcriptionOptions: [.punctuation],
                                               reportingOptions: [.volatileResults, .frequentFinalization], attributeOptions: []))
    }

    /// Every language that can be dictated on this iPhone.
    static func languages() async -> [String] {
        var all = Set(await DictationTranscriber.supportedLocales.map { $0.identifier(.bcp47) })
        if SpeechTranscriber.isAvailable { all.formUnion(await SpeechTranscriber.supportedLocales.map { $0.identifier(.bcp47) }) }
        return all.sorted()
    }

    private var module: any SpeechModule {
        switch self {
        case .speech(let m): m
        case .dictation(let m): m
        }
    }

    private var locale: Locale? {
        switch self {
        case .speech(let m): m.selectedLocales.first
        case .dictation(let m): m.selectedLocales.first
        }
    }

    /// Without a connection the older recognizer may still have what the keyboard's dictation uses.
    func loaded(_ progress: @escaping @MainActor @Sendable (Double) -> Void) async throws -> any Recognizer {
        if await AssetInventory.status(forModules: [module]) == .installed { return self }
        do {
            try await load(progress)
            return self
        } catch {
            try Task.checkCancellation()
            guard case .speech = self, let locale, let older = await Self.older(locale),
                  await AssetInventory.status(forModules: [older.module]) == .installed else { throw error }
            return older
        }
    }

    private func load(_ progress: @escaping @MainActor @Sendable (Double) -> Void) async throws {
        // An app may hold only a few languages.
        let held = await AssetInventory.reservedLocales
        if let locale, held.count >= AssetInventory.maximumReservedLocales, !held.contains(where: { $0.identifier(.bcp47) == locale.identifier(.bcp47) }),
           let first = held.first {
            await AssetInventory.release(reservedLocale: first)
        }
        guard let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) else { return }
        await progress(0)
        let watch = request.progress.observe(\.fractionCompleted) { p, _ in
            let done = p.fractionCompleted
            Task { @MainActor in progress(done) }
        }
        defer { watch.invalidate() }
        try await request.downloadAndInstall()
    }

    func hear(_ sound: AsyncStream<Sound>, _ take: @escaping @MainActor @Sendable (_ words: String, _ done: Bool) -> Void) async throws {
        // Kept in memory for a while: the next start is quicker.
        let analyzer = SpeechAnalyzer(modules: [module], options: .init(priority: .userInitiated, modelRetention: .lingering))
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else { throw CocoaError(.featureUnsupported) }
        let (input, feed) = AsyncStream<AnalyzerInput>.makeStream()
        try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { try await results(take) }
                group.addTask {
                    defer { feed.finish() }
                    try await analyzer.start(inputSequence: input)
                    let converter = SoundConverter(to: format)
                    for await s in sound {
                        if let b = converter.convert(s.buffer) { feed.yield(AnalyzerInput(buffer: b)) }
                    }
                    feed.finish()
                    try await analyzer.finalizeAndFinishThroughEndOfInput()
                }
                // Not `waitForAll`: it would go on listening after one of them failed.
                while try await group.next() != nil {}
            }
        } onCancel: {
            Task { await analyzer.cancelAndFinishNow() }
        }
    }

    private func results(_ take: @escaping @MainActor @Sendable (String, Bool) -> Void) async throws {
        switch self {
        case .speech(let m): for try await r in m.results { await take(String(r.text.characters), r.isFinal) }
        case .dictation(let m): for try await r in m.results { await take(String(r.text.characters), r.isFinal) }
        }
    }
}

/// From the microphone's format to the recognizer's.
nonisolated private final class SoundConverter {
    private let format: AVAudioFormat
    private var converter: AVAudioConverter?

    init(to format: AVAudioFormat) { self.format = format }

    func convert(_ b: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard b.format != format else { return b }
        if converter?.inputFormat != b.format {
            converter = AVAudioConverter(from: b.format, to: format)
            // Else the first samples are held back.
            converter?.primeMethod = .none
        }
        let room = AVAudioFrameCount((Double(b.frameLength) * format.sampleRate / b.format.sampleRate).rounded(.up)) + 16
        guard let converter, let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: room) else { return nil }
        nonisolated(unsafe) var next: AVAudioPCMBuffer? = b
        let status = converter.convert(to: out, error: nil) { _, status in
            defer { next = nil }
            status.pointee = next == nil ? .noDataNow : .haveData
            return next
        }
        return status == .error || out.frameLength == 0 ? nil : out
    }
}
