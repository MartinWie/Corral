#!/bin/bash
# The iPhone app's recognizer code on this Mac with recorded speech (German and English, with pauses): the simulator
# has no recognizer. Nothing is played or recorded. A missing language model is downloaded once, by macOS.
set -euo pipefail
cd "$(dirname "$0")/.."
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
cat > "$T/main.swift" <<'SWIFT'
import AVFoundation

func run(_ path: String, _ language: String, _ wanted: [String]) async throws -> Bool {
    let file = try AVAudioFile(forReading: URL(filePath: path)), step = AVAudioFrameCount(file.processingFormat.sampleRate / 10)
    let (sound, out) = AsyncStream<Sound>.makeStream()
    while file.framePosition < file.length {
        let b = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: step)!
        try file.read(into: b, frameCount: step)
        out.yield(Sound(buffer: b))
    }
    out.finish()
    guard let model = await SpeechModel.find(language) else { print("\(language): no model"); return false }
    var text = DictatedText()
    try await model.loaded { _ in }.hear(sound) { text.hear($0, done: $1) }
    let missing = wanted.filter { !text.text.localizedCaseInsensitiveContains($0) }
    print("\(missing.isEmpty ? "ok" : "FAILED, without \(missing)")  \(language): \(text.text)")
    return missing.isEmpty
}

Task {
    do {
        let a = CommandLine.arguments
        let german = try await run(a[1], "de-DE", ["Fehler", "Tests laufen", "noch fehlt", "Datei"])
        let english = try await run(a[2], "en-US", ["Please look", "run the tests", "still missing", "file"])
        exit(german && english ? 0 : 1)
    } catch { print("FAILED: \(error)"); exit(1) }
}
dispatchMain()
SWIFT
say -v Anna -o "$T/de.aiff" 'Schau dir bitte den Fehler an. [[slnc 4000]] Danach lass die Tests laufen und sag mir, was noch fehlt. [[slnc 2500]] Ändere nichts an der Datei. [[slnc 500]]'
say -v Samantha -o "$T/en.aiff" 'Please look at the login page. [[slnc 4000]] Then run the tests and tell me what is still missing. [[slnc 2500]] Do not change the file. [[slnc 500]]'
swiftc -swift-version 6 -default-isolation MainActor -enable-upcoming-feature NonisolatedNonsendingByDefault \
    -enable-upcoming-feature InferIsolatedConformances ios/Corral/SpeechModel.swift "$T/main.swift" -o "$T/speech"
"$T/speech" "$T/de.aiff" "$T/en.aiff"
