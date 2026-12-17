import AVFoundation
import AppKit

/// The menu bar icon: shows what Okay Computer is doing, mutes it, quits it.
@MainActor final class App: NSObject, NSApplicationDelegate {
    private let icon = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let state = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let mute = NSMenuItem(title: "Mute Microphone", action: #selector(toggleMute), keyEquivalent: "m")
    private let assistant = Assistant(speaker: Speaker(engine: AVAudioEngine()))

    func applicationDidFinishLaunching(_: Notification) {
        let menu = NSMenu()
        mute.target = self
        menu.items = [
            state, .separator(), mute,
            NSMenuItem(title: "Quit Okay Computer", action: #selector(NSApplication.terminate), keyEquivalent: "q"),
        ]
        icon.menu = menu
        assistant.onStatus = { [unowned self] in show($0) }
        show(.loading)
        log("launched")
        Task {
            guard await AVCaptureDevice.requestAccess(for: .audio) else {
                state.title = "Allow the microphone in System Settings, then reopen"
                return
            }
            do { try assistant.speaker.open { [assistant] in assistant.ears.hear($0) } } catch {
                state.title = "The microphone didn't start: \(error.localizedDescription)"
                return
            }
            await assistant.start()
        }
    }

    func applicationWillTerminate(_: Notification) { assistant.codex.stop() }

    @objc private func toggleMute() {
        assistant.muted.toggle()
        mute.state = assistant.muted ? .on : .off
    }

    private func show(_ status: Assistant.Status) {
        state.title = status.rawValue
        let symbol = switch status {
        case .loading: "hourglass"
        case .off: "moon.zzz"
        case .ready: "waveform"
        case .listening: "ear"
        case .working: "gearshape"
        case .speaking: "speaker.wave.2"
        case .muted: "mic.slash"
        case .failed: "exclamationmark.triangle"
        }
        icon.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: status.rawValue)
    }
}

setvbuf(stdout, nil, _IOLBF, 0)
if let test = CommandLine.arguments.firstIndex(of: "--hear") {
    let steps = Array(CommandLine.arguments[(test + 1)...])
    Task { @MainActor in await hearFiles(steps) }
    RunLoop.main.run()
} else {
    MainActor.assumeIsolated {
        let delegate = App()
        NSApplication.shared.delegate = delegate
        NSApplication.shared.setActivationPolicy(.accessory)
        // NSApplication doesn't keep its delegate alive, so hold it here while the app runs.
        withExtendedLifetime(delegate) { NSApplication.shared.run() }
    }
}
