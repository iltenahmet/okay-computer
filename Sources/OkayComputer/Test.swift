import FluidAudio
import Foundation

/// `OkayComputer --hear a.wav idle 2 b.wav talking 1 c.wav` feeds recordings through the real app at normal
/// speed, with no microphone and no sound. `idle` waits until Okay Computer has finished, `talking` until it
/// starts to speak, and a number waits that many seconds.
@MainActor func hearFiles(_ steps: [String]) async {
    let assistant = Assistant(speaker: Speaker(engine: nil))
    var lastWord = Date(), sound: [Float] = []
    assistant.speaker.onPlay = {
        log(String(format: "SAYS %.2fs after the last word: ", Date().timeIntervalSince(lastWord)) + $0)
    }
    assistant.onStatus = { log("[\($0.rawValue)]") }
    assistant.muted = !Settings.microphone
    await assistant.start()

    // The microphone never stops, so neither does this.
    Task {
        var next = Date()
        while true {
            let piece = Array(sound.prefix(1600))
            sound.removeFirst(piece.count)
            if !piece.isEmpty, sound.isEmpty { lastWord = Date() }
            assistant.ears.hear(piece + [Float](repeating: 0, count: 1600 - piece.count))
            next += 0.1
            try? await Task.sleep(for: .seconds(max(0, next.timeIntervalSinceNow)))
        }
    }
    func wait(upTo limit: Double = 120, _ done: () -> Bool) async {
        let end = Date() + limit
        while !done(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
        if !done() { log("GAVE UP WAITING") }
    }
    for step in steps {
        switch step {
        case "idle":
            try? await Task.sleep(for: .seconds(1.5))
            await wait { assistant.isIdle }
        case "talking": await wait { assistant.speaker.isTalking }
        case _ where Double(step) != nil: try? await Task.sleep(for: .seconds(Double(step)!))
        default:
            log("PLAYING \(step)")
            var clip = (try? AudioConverter().resampleAudioFile(URL(fileURLWithPath: step))) ?? []
            while let last = clip.last, abs(last) < 0.01 { clip.removeLast() }
            sound += clip
            await wait { sound.isEmpty }
        }
    }
    assistant.codex.stop()
    exit(0)
}
