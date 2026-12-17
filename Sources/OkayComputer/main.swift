import AVFoundation
import AppKit

/// The menu bar icon: shows what Okay Computer is doing, and opens the window.
@MainActor final class App: NSObject, NSApplicationDelegate {
    private let icon = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let assistant = Assistant(speaker: Speaker(engine: AVAudioEngine()))
    private lazy var panel = Panel(assistant)

    func applicationDidFinishLaunching(_: Notification) {
        icon.button?.target = self
        icon.button?.action = #selector(openWindow)
        assistant.onStatus = { [unowned self] in show($0, assistant.problem) }
        show(.loading)
        log("launched")
        Task {
            guard await AVCaptureDevice.requestAccess(for: .audio) else {
                return show(.failed, "Okay Computer isn't allowed to use the microphone. Allow it in System Settings, "
                    + "under Privacy & Security, Microphone, then reopen Okay Computer.")
            }
            do { try assistant.speaker.open { [assistant] in assistant.ears.hear($0) } } catch {
                log("microphone failed: \(error)")
                return show(.failed, "The microphone didn't start. Quit and reopen Okay Computer. (\(error.localizedDescription))")
            }
            assistant.muted = !Settings.microphone
            await assistant.start()
            await panel.refresh()
        }
    }

    func applicationWillTerminate(_: Notification) { assistant.codex.stop() }

    /// Opening the app again from Finder shows the window too.
    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows _: Bool) -> Bool {
        openWindow()
        return false
    }

    @objc private func openWindow() { panel.open() }

    private func show(_ status: Assistant.Status, _ problem: String = "") {
        panel.show(status, problem)
        icon.button?.image = NSImage(systemSymbolName: status.symbol, accessibilityDescription: "Okay Computer: " + status.title)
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
