import AVFoundation
import FluidAudio

/// Anything that can turn a sentence into sound. Another voice only has to implement this.
protocol Voice {
    /// 24 kHz mono samples, delivered as they are made.
    func speak(_ text: String) async throws -> AsyncThrowingStream<[Float], Error>
}

struct LocalVoice: Voice {
    let manager: PocketTtsSmallManager

    init(_ model: PocketTtsSmallModel = .phonon31m) async throws {
        manager = PocketTtsSmallManager(model: model)
        try await manager.initialize()
        for try await _ in try await speak("Ready.") {}  // the first run is slow
    }

    func speak(_ text: String) async throws -> AsyncThrowingStream<[Float], Error> {
        let frames = try await manager.synthesizeStreaming(text: text, voice: Settings.voice)
        return AsyncThrowingStream { out in
            let task = Task {
                do {
                    for try await frame in frames { out.yield(frame.samples) }
                    out.finish()
                } catch { out.finish(throwing: error) }
            }
            out.onTermination = { _ in task.cancel() }
        }
    }
}

/// The microphone, the voice and the sounds share one audio engine, so macOS can
/// remove its own voice from what the microphone hears.
@MainActor final class Speaker {
    /// Few and soft, so they're easy to ignore. While it works there is only a faint hum.
    enum Cue { case on, off, done }

    var voice: Voice?
    /// Wait before starting the next sentence, because the user is talking.
    var hold = false
    var onPlay: (String) -> Void = { _ in }
    var isTalking: Bool { (worker != nil && !hold) || busyUntil > Date() }

    private let engine: AVAudioEngine?
    private let talk = AVAudioPlayerNode(), cues = AVAudioPlayerNode(), hum = AVAudioPlayerNode()
    private let pace = AVAudioUnitTimePitch()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!
    private var sentences: [(text: String, volume: Float)] = []
    /// Everything said since it last fell silent, and when that sound ended, so Okay Computer never answers itself.
    private(set) var said = "", quietSince = Date.distantPast
    private var worker: Task<Void, Never>?, sampling = false
    private var busyUntil = Date.distantPast

    /// Without an engine nothing is played or recorded. The tests use that.
    init(engine: AVAudioEngine?) { self.engine = engine }

    func open(microphone: @escaping ([Float]) -> Void) throws {
        guard let engine else { return }
        try engine.inputNode.setVoiceProcessingEnabled(true)
        engine.inputNode.voiceProcessingOtherAudioDuckingConfiguration =
            .init(enableAdvancedDucking: false, duckingLevel: .min)
        for node in [talk, cues, hum, pace] { engine.attach(node) }
        engine.connect(talk, to: pace, format: format)
        for node in [pace, cues, hum] { engine.connect(node, to: engine.mainMixerNode, format: format) }
        try begin(microphone)
        // Headphones connected, speakers changed: start again on the new device.
        NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { _ in
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(0.5))
                engine.stop()
                do { try self.begin(microphone) } catch { log("audio restart failed: \(error)") }
            }
        }
    }

    func setMicrophone(muted: Bool) { engine?.inputNode.isVoiceProcessingInputMuted = muted }

    private func begin(_ microphone: @escaping ([Float]) -> Void) throws {
        guard let engine else { return }
        let source = engine.inputNode.outputFormat(forBus: 0)
        // With no usable device, connecting raises an error Swift can't catch, so stop here instead.
        guard source.sampleRate > 0, source.channelCount > 0 else {
            throw Codex.Failure(errorDescription: "There is no working microphone.")
        }
        let mono = AVAudioFormat(standardFormatWithSampleRate: source.sampleRate, channels: 1)!
        let target = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        guard let converter = AVAudioConverter(from: mono, to: target) else { return }
        // Left alone, the mixer runs at 44.1 kHz and voice processing refuses to start (error -10875).
        // Its output side reports 0 Hz by now, so use the microphone's rate: voice processing shares one.
        engine.connect(
            engine.mainMixerNode, to: engine.outputNode,
            format: AVAudioFormat(standardFormatWithSampleRate: source.sampleRate, channels: 2))
        engine.inputNode.removeTap(onBus: 0)
        engine.inputNode.installTap(onBus: 0, bufferSize: 2048, format: source) { buffer, _ in
            // Voice processing can report several channels; the cleaned voice is the first.
            guard let first = buffer.floatChannelData?[0],
                let one = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: buffer.frameLength),
                let out = AVAudioPCMBuffer(
                    pcmFormat: target,
                    frameCapacity: AVAudioFrameCount(Double(buffer.frameLength) * 16_000 / source.sampleRate) + 64)
            else { return }
            one.frameLength = buffer.frameLength
            one.floatChannelData![0].update(from: first, count: Int(buffer.frameLength))
            var given = false
            converter.convert(to: out, error: nil) { _, status in
                status.pointee = given ? .noDataNow : .haveData
                defer { given = true }
                return given ? nil : one
            }
            microphone(Array(UnsafeBufferPointer(start: out.floatChannelData![0], count: Int(out.frameLength))))
        }
        engine.prepare()
        try engine.start()
        talk.play()
        cues.play()
        log("microphone on: \(source.channelCount) channels, \(Int(source.sampleRate)) Hz")
    }

    func say(_ sentence: String, softly: Bool = false) {
        sentences.append((sentence, softly ? 0.55 : 1))
        if worker == nil { worker = Task { await work() } }
    }

    /// Lets the window play a sample of the voice, even while it's off.
    func sample(_ sentence: String) {
        guard worker == nil else { return }
        sampling = true
        say(sentence)
    }

    /// Silence now, and forget anything still waiting to be said.
    func cut() {
        if isTalking { quietSince = Date() }
        (sentences, sampling) = ([], false)
        worker?.cancel()
        worker = nil
        busyUntil = .distantPast
        if let engine, engine.isRunning {
            talk.stop()
            talk.play()
        }
    }

    private func work() async {
        while !Task.isCancelled, !sentences.isEmpty {
            if hold, !sampling {
                try? await Task.sleep(for: .milliseconds(50))
                continue
            }
            let (sentence, volume) = sentences.removeFirst()
            if Date() > max(busyUntil, quietSince) + 2 { said = "" }
            said += " " + sentence
            var first = true
            let speed = Settings.speed
            (pace.rate, pace.bypass) = (Float(speed), speed == 1)
            do {
                guard let voice else { break }
                for try await samples in try await voice.speak(sentence) {
                    if Task.isCancelled { return }
                    if first { onPlay(sentence) }
                    first = false
                    busyUntil = max(busyUntil, Date()) + Double(samples.count) / format.sampleRate / speed
                    quietSince = busyUntil
                    play(samples.map { $0 * volume }, on: talk)
                }
            } catch { log("voice failed: \(error)") }
        }
        if !Task.isCancelled { (worker, sampling) = (nil, false) }
    }

    func play(_ cue: Cue) {
        log("♪ \(cue)")
        switch cue {
        case .on: play(Self.chime(392, 523), on: cues)
        case .off: play(Self.chime(523, 392), on: cues)
        case .done: play(Self.chime(440), on: cues)
        }
    }

    /// A low hum that slowly swells and fades for as long as this is true.
    var isHumming = false {
        didSet {
            guard isHumming != oldValue else { return }
            log(isHumming ? "♪ humming" : "♪ hum fades")
            guard let engine, engine.isRunning else { return }
            fade?.cancel()
            if isHumming {
                hum.stop()
                hum.volume = 1
                play(Self.swell, on: hum, options: .loops)
                hum.play()
            } else {
                fade = Task {
                    while hum.volume > 0.02 {
                        hum.volume *= 0.75
                        try? await Task.sleep(for: .milliseconds(30))
                        if Task.isCancelled { return }
                    }
                    hum.stop()
                }
            }
        }
    }
    private var fade: Task<Void, Never>?

    /// Silent at both ends, so it loops without a click.
    private static let swell = sound(5) { time in
        let chord = [220.0, 277.2, 330].reduce(0) { $0 + sin(2 * .pi * $1 * time) } / 3
        return 0.05 * (0.5 - 0.5 * cos(2 * .pi * time / 5)) * chord
    }

    private static func chime(_ hertz: Double...) -> [Float] {
        sound(0.9) { time in
            hertz.enumerated().reduce(0) { sum, note in
                let t = time - Double(note.offset) * 0.15
                return t < 0 ? sum : sum + 0.09 * min(t / 0.02, 1) * exp(-t * 6) * sin(2 * .pi * note.element * t)
            }
        }
    }

    private static func sound(_ seconds: Double, _ wave: (_ time: Double) -> Double) -> [Float] {
        (0..<Int(seconds * 24_000)).map { Float(wave(Double($0) / 24_000)) }
    }

    private func play(_ samples: [Float], on node: AVAudioPlayerNode, options: AVAudioPlayerNodeBufferOptions = []) {
        guard let engine, engine.isRunning, !samples.isEmpty,
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))
        else { return }
        buffer.frameLength = buffer.frameCapacity
        let volume = node === talk ? 1 : Float(Settings.sounds)
        buffer.floatChannelData![0].update(from: samples.map { $0 * volume }, count: samples.count)
        node.scheduleBuffer(buffer, at: nil, options: options)
    }
}
