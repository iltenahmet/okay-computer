import AppKit
import ServiceManagement
import SwiftUI

/// What the user has chosen, and what has to survive a restart. Read at the moment of use, so a change counts from the next sentence.
enum Settings {
    private static let defaults: [String: Any] = [
        "microphone": true, "voice": "en_us_Zoey", "speed": 1.0, "sounds": 1.0,
    ]
    private static let store: UserDefaults = {
        UserDefaults.standard.register(defaults: defaults)
        return .standard
    }()
    static var microphone: Bool { store.bool(forKey: "microphone") }
    static var voice: String { store.string(forKey: "voice") ?? "en_us_Zoey" }
    static var speed: Double { min(2, max(0.8, (store.double(forKey: "speed") * 10).rounded() / 10)) }
    /// How loud the sounds are; 1 is as designed.
    static var sounds: Double { min(2, max(0, store.double(forKey: "sounds"))) }
    /// The Codex conversation to carry on after a restart, and the instructions it was last given.
    static var thread: String? {
        get { store.string(forKey: "thread") }
        set { store.set(newValue, forKey: "thread") }
    }
    static var instructions: String? {
        get { store.string(forKey: "instructions") }
        set { store.set(newValue, forKey: "instructions") }
    }
}

extension Assistant.Status {
    /// What the menu bar icon and the window call it.
    var look: (symbol: String, title: String, color: Color) {
        switch self {
        case .loading: ("hourglass", "Getting ready…", .secondary)
        case .off: ("moon.zzz", "Off", .secondary)
        case .ready: ("waveform", "On", .green)
        case .listening: ("ear", "Listening…", .green)
        case .working: ("gearshape", "Working…", .blue)
        case .speaking: ("speaker.wave.2", "Talking…", .blue)
        case .muted: ("mic.slash", "Microphone off", .secondary)
        case .failed: ("exclamationmark.triangle", "Not working", .red)
        }
    }
    var symbol: String { look.symbol }
    var title: String { look.title }
    var color: Color { look.color }
}

/// What the window shows. It only watches: nothing hands-free depends on it, and it's gone when the app quits.
@MainActor final class Panel: ObservableObject {
    struct Line: Identifiable { let id = UUID(), fromUser: Bool; var text: String }

    @Published var status = Assistant.Status.loading
    @Published var isOn = false
    @Published var problem = ""
    @Published var lines: [Line] = []
    @Published var account = "Checking…"
    @Published var model = "Checking…"
    @Published var voices = [Settings.voice]
    let assistant: Assistant
    private var window: NSWindow?

    init(_ assistant: Assistant) {
        self.assistant = assistant
        assistant.onLine = { [weak self] in self?.add($1, fromUser: $0) }
    }

    func open() {
        let window = self.window ?? NSWindow(contentViewController: NSHostingController(rootView: PanelView(panel: self)))
        if self.window == nil {
            window.title = "Okay Computer"
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.isReleasedWhenClosed = false
            window.center()
            self.window = window
        }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        Task { await refresh() }
    }

    func show(_ status: Assistant.Status, _ problem: String) {
        (self.status, self.problem, isOn) = (status, problem, assistant.isOn)
        if status == .failed { (account, model) = ("Unknown", "Unknown") }
    }

    func turn(on: Bool) {
        on ? assistant.turnOn() : assistant.turnOff()
        isOn = on
    }

    func add(_ text: String, fromUser: Bool) {
        guard text.contains(where: { $0.isLetter || $0.isNumber }) else { return }
        if let last = lines.last, last.fromUser == fromUser, !fromUser || text.hasPrefix(last.text) {
            // More of the same reply, or the rest of a request that was sent too early.
            lines[lines.count - 1].text = fromUser ? text : last.text + " " + text
        } else {
            lines = lines.suffix(49) + [Line(fromUser: fromUser, text: text)]
        }
    }

    /// Ask Codex who is signed in, and the voice which names it has.
    func refresh() async {
        if let found = try? await (assistant.speaker.voice as? LocalVoice)?.manager.availableVoices() {
            voices = found.filter { $0.hasPrefix("en_") || $0 == Settings.voice }  // it speaks English
        }
        guard status != .loading, status != .failed else { return }
        if let answer = try? await assistant.codex.call("account/read", ["refreshToken": false]) {
            let found = answer["account"] as? JSON
            let plan = (found?["planType"] as? String ?? "").capitalized
            account = switch found?["type"] as? String {
            case "chatgpt": [found?["email"] as? String ?? "Signed in", plan].filter { !$0.isEmpty }.joined(separator: " · ")
            case nil: "Not signed in. Open the ChatGPT app and sign in."
            default: "An API key, billed separately"
            }
        }
        let models = (try? await assistant.codex.call("model/list", [:]))?["data"] as? [JSON]
        model = models?.first { $0["id"] as? String == Assistant.model }?["displayName"] as? String ?? Assistant.model
    }
}

struct PanelView: View {
    @ObservedObject var panel: Panel
    @AppStorage("microphone") private var microphone = true
    @AppStorage("voice") private var voice = "en_us_Zoey"
    @AppStorage("speed") private var speed = 1.0
    @AppStorage("sounds") private var sounds = 1.0
    @State private var opensAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginProblem = ""

    var body: some View {
        Form {
            Section {
                status
                LabeledContent("ChatGPT account", value: panel.account)
                LabeledContent("Model", value: panel.model)
            }
            Section("Conversation") { conversation }
            Section("Settings") {
                Toggle("Microphone", isOn: $microphone)
                    .onChange(of: microphone) { panel.assistant.muted = !microphone }
                Picker("Voice", selection: $voice) {
                    ForEach(panel.voices, id: \.self) { Text($0.split(separator: "_").last ?? "").tag($0) }
                }
                .onChange(of: voice) { panel.assistant.speaker.sample("This is how I sound.") }
                LabeledContent("Speaking speed") {
                    Slider(value: $speed, in: 0.8...2) { if !$0 { panel.assistant.speaker.sample("This is how fast I talk.") } }
                    Text("\(speed, format: .number.precision(.fractionLength(1)))×").monospacedDigit().fixedSize()
                }
                LabeledContent("Sound volume") {
                    Slider(value: $sounds, in: 0...2) { if !$0 { panel.assistant.speaker.play(.done) } }
                }
                Toggle("Open at login", isOn: $opensAtLogin).onChange(of: opensAtLogin) { saveLogin() }
                if !loginProblem.isEmpty { Text(loginProblem).font(.callout).foregroundStyle(.red) }
            }
            Button("Quit Okay Computer") { NSApp.terminate(nil) }.keyboardShortcut("q")
        }
        .formStyle(.grouped)
        .frame(width: 400, height: 700)
    }

    private var status: some View {
        HStack(spacing: 12) {
            Image(systemName: panel.status.symbol).font(.title2).foregroundStyle(panel.status.color).frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(panel.status.title).font(.headline)
                Group {
                    switch panel.status {
                    case .off: Text("Say “Computer on”, or use the switch.")
                    case .ready, .listening, .working, .speaking: Text("Just talk. Say “Computer off” when you're done.")
                    case .muted: Text("It can't hear “Computer on” until you turn the microphone on below.")
                    case .failed: Text(panel.problem)
                    case .loading: Text("This can take a minute the first time.")
                    }
                }
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            Spacer()
            Toggle("Okay Computer", isOn: Binding { panel.isOn } set: { panel.turn(on: $0) })
                .labelsHidden().toggleStyle(.switch).controlSize(.large)
                .disabled([.loading, .failed, .muted].contains(panel.status))
        }
    }

    private var conversation: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if panel.lines.isEmpty {
                    Text("Nothing yet. It's cleared when you quit.").foregroundStyle(.secondary)
                }
                ForEach(panel.lines) { line in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(line.fromUser ? "You" : "Okay Computer").font(.caption).foregroundStyle(.secondary)
                        Text(line.text).textSelection(.enabled)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .defaultScrollAnchor(.bottom)
        .defaultScrollAnchor(.top, for: .alignment)
        .frame(height: 130)
    }

    private func saveLogin() {
        let service = SMAppService.mainApp
        guard opensAtLogin != (service.status == .enabled) else { return }
        do {
            try opensAtLogin ? service.register() : service.unregister()
            loginProblem = ""
        } catch {
            loginProblem = "Your Mac didn't allow that. Check Login Items in System Settings."
            opensAtLogin = service.status == .enabled
        }
    }
}
