import FluidAudio
import Foundation

/// Something said, and how sure we can be that a person near the Mac said it.
struct Heard {
    var text = "", began = Date()
    /// From 0 to 1: how sure the recognizer is of the words, and how much the sound was like a voice.
    var confidence: Float = 0, voice: Float = 0
    var loudness: Float = 0
}

/// Turns audio into text on this Mac. Room talk never leaves this file unless it is meant for Okay Computer.
final class Ears {
    /// Called many times while someone is talking, with the last few seconds as text.
    var onPartial: @MainActor (_ text: String, _ began: Date) -> Void = { _, _ in }
    /// Called at every pause, however short, with what they said since the last one and when they began.
    var onFinal: @MainActor (Heard) -> Void = { _ in }

    private static let rate = 16_000
    private let (audio, input) = AsyncStream<[Float]>.makeStream()
    private let asr = AsrManager(config: .default)
    private var layers = 2

    /// 16 kHz mono samples, in pieces of any size.
    func hear(_ samples: [Float]) { input.yield(samples) }

    func learn(_ names: [String]) async {
        await asr.setCustomVocabulary(names.map { CustomVocabularyTerm(text: $0) })
    }

    func start() async throws {
        let vad = try await VadManager(config: VadConfig(defaultThreshold: 0.6))
        let models = try await AsrModels.downloadAndLoad(version: .ultra)
        layers = models.version.decoderLayers
        try await asr.loadModels(models)
        _ = await transcribe([Float](repeating: 0, count: Self.rate))  // the first run is slow
        Task.detached(priority: .userInitiated) { [self] in await listen(vad) }
    }

    private func listen(_ vad: VadManager) async {
        // A short pause only ends a piece of speech. Assistant decides when the whole request is finished.
        let config = VadSegmentationConfig(minSilenceDuration: 0.25, maxSpeechDuration: 60)
        var state = await vad.makeStreamState()
        var waiting: [Float] = [], before: [Float] = [], speech: [Float] = []
        var talking = false, began = Date(), voice: Float = 0, loudness: Float = 0

        for await samples in audio {
            waiting += samples
            while waiting.count >= VadManager.chunkSize {
                let chunk = Array(waiting.prefix(VadManager.chunkSize))
                waiting.removeFirst(chunk.count)
                guard let result = try? await vad.processStreamingChunk(chunk, state: state, config: config)
                else { continue }
                state = result.state

                if result.event?.isStart == true {
                    (talking, began, speech, voice, loudness) = (true, Date(), before, 0, 0)
                }
                before = Array((before + chunk).suffix(2 * chunk.count))
                guard talking else { continue }
                speech += chunk
                voice = max(voice, result.probability)
                loudness = max(loudness, (chunk.reduce(0) { $0 + $1 * $1 } / Float(chunk.count)).squareRoot())

                // Someone who never pauses is handed over in pieces, so nothing they say is dropped.
                let seconds = speech.count / Self.rate
                if result.event?.isEnd == true || (seconds >= 30 && result.probability < 0.5) || seconds >= 45 {
                    talking = result.event?.isEnd != true
                    var heard = await transcribe(speech)
                    (heard.began, heard.voice, heard.loudness) = (began, voice, loudness)
                    speech = []
                    await MainActor.run { [heard] in onFinal(heard) }
                } else {
                    let (text, start) = (await transcribe(Array(speech.suffix(3 * Self.rate))).text, began)
                    await MainActor.run { onPartial(text, start) }
                }
            }
        }
    }

    private func transcribe(_ samples: [Float]) async -> Heard {
        var decoder = TdtDecoderState.make(decoderLayers: layers)
        let padding = [Float](repeating: 0, count: max(0, Self.rate - samples.count))
        guard let result = try? await asr.transcribe(samples + padding, decoderState: &decoder, language: .english)
        else { return Heard() }
        let text = result.text.replacingOccurrences(
            of: #"\bcloud code\b"#, with: "Claude Code", options: [.regularExpression, .caseInsensitive])
        return Heard(text: text, confidence: result.confidence)
    }
}
