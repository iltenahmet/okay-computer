import AppKit

/// Decides what was meant for Okay Computer, passes it to Codex, and speaks what comes back.
@MainActor final class Assistant {
    static let instructions = """
        You operate this Mac by voice for someone who can't see the screen. Replies are spoken: one or two short \
        English sentences, plain words.
        Use computer use for apps; never script them. Use the shell for files and system facts.
        Orca agents: `orca agent list`, `orca agent read <id> --limit 3`, `orca agent send <id> "<text>"`. Send only \
        when asked, in the user's exact words. Never do the agent's work.
        Get a yes before messaging a person, deleting or spending.
        Before a slow step, say what you're doing in under eight words.
        If something makes no sense or isn't meant for you, reply only IGNORE.
        """

    enum Status: String { case loading, off, ready, listening, working, speaking, muted, failed }

    static let model = "gpt-6.1-terra"
    let ears = Ears(), speaker: Speaker, codex = Codex()
    var onStatus: (Status) -> Void = { _ in }
    /// Every request and everything said back, for the window.
    var onLine: (_ fromUser: Bool, _ text: String) -> Void = { _, _ in }
    /// The last thing that went wrong, in plain words.
    private(set) var problem = ""
    var muted = false { didSet { speaker.setMicrophone(muted: muted) } }
    private(set) var status = Status.loading { didSet { if status != oldValue { onStatus(status) } } }
    var isIdle: Bool { turn == nil && !sending && !speaker.isTalking && question == nil && !listening }

    private struct Question { let id: Any; let yes, no: JSON; var answers: String? }
    private var question: Question?
    private var thread: String?, turn: String?, sending = false, failed = false
    private var item = "", mutedItem = "", unsaid = ""
    /// The newest thing Codex wrote about the step it's on. It's only spoken if the job runs long.
    private var update = "", isUpdate = false, askedAt = Date.distantPast
    /// "Computer on" and "Computer off". While it's off, nothing said is kept, sent or answered.
    private(set) var isOn = false
    /// The request being spoken. It can have pauses in it, and is sent once `sendAt` passes in silence.
    private var listening = false, request = "", continued = false, lastRequest = ""
    private var orderTaken = false, names: Set<String> = [], usualLoudness: Float = 0
    private var userTalking = false, sendAt = Date.distantPast
    /// Until this moment, more speech belongs to the request that was just sent.
    private var continueUntil = Date.distantPast
    /// Codex has started doing things, so starting the request over could do them twice.
    private var hasActed = false
    private var endedTurn: String?, wasTalking = false, owesBell = false
    private var line: Task<Void, Never>?

    init(speaker: Speaker) {
        self.speaker = speaker
        ears.onPartial = { [unowned self] in heardPart($0, began: $1) }
        ears.onFinal = { [unowned self] in heard($0) }
        codex.onEvent = { [unowned self] in happened($0, $1) }
        codex.onRequest = { [unowned self] in asked($0, $1, $2) }
        codex.onExit = { [unowned self] in
            (turn, thread, failed, question) = (nil, nil, true, nil)
            fail("Codex stopped. Quit and reopen me.")
        }
    }

    func start() async {
        do {
            speaker.voice = try await LocalVoice()
            let environment = await loginEnvironment()
            try codex.start(environment: environment)
            _ = try await codex.call("initialize", [
                "clientInfo": ["name": "okay-computer", "title": "Okay Computer", "version": "0.1"],
                "capabilities": ["experimentalApi": true],
            ])
            codex.notify("initialized")
            try await openThread()
            try await ears.start()
        } catch {
            log("start failed: \(error)")
            failed = true
            return fail(error.localizedDescription)
        }
        Task {
            while true {
                let agents = await agentNames(loginEnvironment())
                let known = ["Computer on", "Computer off", "Orca", "Claude Code", "Codex"] + agents
                names = Set(known.flatMap { $0.lowercased().split(separator: " ").map(String.init) })
                await ears.learn(known)
                try? await Task.sleep(for: .seconds(300))
            }
        }
        Task { while true { tick(); try? await Task.sleep(for: .milliseconds(100)) } }
        let forgot = Settings.thread != nil && Settings.thread != thread
        speaker.say(
            (forgot ? "I couldn't reopen our last conversation, so I'm starting fresh." : "Ready.")
                + (muted ? " The microphone is off." : " Say, computer on."))
    }

    /// Carries on the last Codex conversation, so a restart doesn't wipe what it knows.
    private func openThread() async throws {
        // Full access, because controlling apps and reaching Orca don't work from Codex's sandbox.
        let options: JSON = [
            "model": Self.model, "cwd": NSHomeDirectory(), "sandbox": "danger-full-access",
            "approvalPolicy": "never", "developerInstructions": Self.instructions,
        ]
        if let last = Settings.thread {
            do {
                _ = try await codex.call("thread/resume", options.merging(["threadId": last, "excludeTurns": true]) { $1 })
                thread = last
                log("carrying on the last conversation")
                // It would keep following the instructions it started with, so add the current ones when they differ.
                let update: JSON = ["type": "message", "role": "developer", "content": [
                    ["type": "input_text", "text": "These instructions replace all earlier ones.\n" + Self.instructions],
                ]]
                if Settings.instructions != Self.instructions,
                    (try? await codex.call("thread/inject_items", ["threadId": last, "items": [update]])) != nil
                {
                    log("gave it the current instructions")
                    Settings.instructions = Self.instructions
                }
                return
            } catch { log("couldn't carry on the last conversation: \(error)") }
        }
        thread = (try await codex.call("thread/start", options)["thread"] as? JSON)?["id"] as? String
    }

    // MARK: Hearing

    /// Finds "Computer on" or "Computer off" where it opens a sentence, so "my computer is on the desk" does nothing.
    private static func command(_ word: String, in text: String) -> Range<String.Index>? {
        text.range(
            of: #"(^|[.?!]\s)\W*((hey|ok|okay)\W+)?computer\W+"# + word + #"\b(?!\s+(the|my|a|an|this|that|his|her|our|your|their|which|top|fire)\b)"#,
            options: [.regularExpression, .caseInsensitive])
    }

    private static func isStop(_ text: String) -> Bool {
        text.range(
            of: #"^\W*(computer\W+)?(please )?(stop|cancel|never ?mind|shut up|be quiet|quiet|enough|that's enough)( it| that| talking| please)?\W*$"#,
            options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func yesOrNo(_ text: String) -> Bool? {
        func opens(_ words: String) -> Bool {
            text.range(of: #"^\W*("# + words + #")\b"#, options: [.regularExpression, .caseInsensitive]) != nil
        }
        return opens("yes|yeah|yep|yup|sure|ok|okay|go ahead|do it|allow|approve|please do") ? true : opens("no|nope|nah|don't") ? false : nil
    }

    private static func isFiller(_ text: String) -> Bool {
        text.range(of: #"^\W*((u+[mh]+|m+|mhm|h+m+|huh|er+|ah+)\W*)*$"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Echo cancellation can let a little of the spoken reply back in. The first words are judged loosely,
    /// since a wrong guess only delays the reaction. The whole of it must repeat several pairs of words,
    /// because a real answer often reuses a few.
    private func isOwnVoice(_ text: String, began: Date, whole: Bool) -> Bool {
        guard began < speaker.quietSince + 0.3 else { return false }
        func words(_ text: String) -> [String] {
            text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        }
        func pairs(_ words: [String]) -> [String] { zip(words, words.dropFirst()).map { $0 + " " + $1 } }
        let (heard, said) = (words(text), words(speaker.said))
        let (mine, all) = whole ? (pairs(heard), Set(pairs(said))) : (heard, Set(said))
        return mine.count >= (whole ? 3 : 1) && mine.filter(all.contains).count * 2 >= mine.count
    }

    /// Through laptop speakers its own voice also comes back too garbled to compare, as a few odd words.
    /// So while it talks, only "stop", "Computer on" and "Computer off" count.
    private func mayBeEcho(_ text: String, began: Date) -> Bool {
        // While it talks, nothing but an order counts. Just after, a few odd words are still likely to be echo.
        speaker.isTalking || began < speaker.quietSince
            || (began < speaker.quietSince + 1.2 && text.split(separator: " ").count < 5)
    }

    /// Room noise also comes out as words, usually a few odd ones. A short phrase is only believed when it is
    /// certain, in English, and about as loud as they usually are.
    private func isClear(_ heard: Heard) -> Bool {
        let words = heard.text.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "'" }.map(String.init)
        guard !words.isEmpty, heard.voice >= 0.95 else { return false }
        if words.count > 4 {
            if heard.confidence >= 0.8 { usualLoudness = heard.loudness }
            return heard.confidence >= 0.6
        }
        guard heard.loudness >= usualLoudness * 0.15 else { return false }
        if Self.isStop(heard.text) || Self.yesOrNo(heard.text) != nil { return heard.confidence >= 0.4 }
        if listening, !request.isEmpty { return heard.confidence >= 0.6 }  // a piece of a longer request
        return heard.confidence >= 0.75 && words.allSatisfy { word in
            names.contains(word) || word.allSatisfy(\.isNumber) || NSSpellChecker.shared.checkSpelling(
                of: word, startingAt: 0, language: "en", wrap: false, inSpellDocumentWithTag: 0, wordCount: nil).length == 0
        }
    }

    /// "Stop" at the end of what came in while it talks, unless it just said that word itself.
    private func stopsTalking(_ text: String) -> Bool {
        speaker.isTalking && !speaker.said.lowercased().contains("stop")
            && text.range(of: #"\bstop\W*$"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private func heardPart(_ text: String, began: Date) {
        guard !orderTaken else { return }
        if isOn, !muted, stopsTalking(text) {
            orderTaken = true
            return stop()
        }
        if isOn, !muted, speaker.isTalking, text.range(of: #"\bcomputer,? off\W*$"#, options: [.regularExpression, .caseInsensitive]) != nil {
            orderTaken = true
            return turnOff()
        }
        guard isOn, !muted, Self.isStop(text) || !isOwnVoice(text, began: began, whole: false) else { return }
        userTalking = true
        guard !listening, !Self.isFiller(text), Self.isStop(text) || !mayBeEcho(text, began: began) else { return }
        if turn != nil || sending, !hasActed, began < continueUntil, question == nil {
            log("still talking, so taking that back")  // they had only paused
            (request, continued) = (lastRequest, true)
            interrupt()
        }
        hush()
        open()
    }

    private func heard(_ heard: Heard) {
        let (text, began) = (heard.text, heard.began)
        userTalking = false
        if orderTaken { return orderTaken = false }
        let isOrder = Self.isStop(text) || Self.command("(on|off|of)", in: text) != nil
        let clear = isClear(heard)
        if !clear, !text.isEmpty {
            log(String(format: "ignored, unclear (certainty %.2f, voice %.2f, loudness %.3f): ", heard.confidence, heard.voice, heard.loudness) + text)
        }
        guard !muted, clear || (isOrder && heard.confidence >= 0.4),
            isOrder || !(isOwnVoice(text, began: began, whole: true) || (request.isEmpty && mayBeEcho(text, began: began)))
        else {
            if listening, request.isEmpty { close() }
            return
        }

        var words = text
        if let on = Self.command("on", in: text) {
            words = String(text[on.upperBound...])
            usualLoudness = heard.loudness
            if !isOn || words.filter(\.isLetter).isEmpty { turnOn() }
        }
        guard isOn else { return }
        let off = Self.command("(off|of)", in: words)
        if let off { words = String(words[..<off.lowerBound]) }
        take(words.trimmingCharacters(in: .whitespacesAndNewlines.union([",", ".", "-"])))
        if off != nil { turnOff() }
    }

    private func take(_ said: String) {
        var words = said
        if Self.isStop(words) { return stop() }
        if Self.isFiller(words) {  // "um" buys time
            if listening { sendAt = request.isEmpty ? Date() : max(sendAt, Date() + 5) }
            return
        }
        if question != nil, answer(words) { return }
        if !listening { hush(); open() }

        // "That's it" or "go ahead" as a sentence of its own ends a request that has something in it.
        let end = words.range(
            of: #"(^|[.?!]\s+)(ok |okay |and )?(that's it|that's all|that is all|go ahead|send it|i'm done|over)\W*$"#,
            options: [.regularExpression, .caseInsensitive])
        if let end { words = String(words[..<end.lowerBound]) }
        let gap = request.last.map { ".?!,".contains($0) } == false ? ". " : " "
        let both = [request, words].filter { !$0.isEmpty }.joined(separator: gap)
        request = both.isEmpty ? said : both  // "Send it" on its own is the request
        if end != nil { return submit() }
        sendAt = Date() + Self.patience(request)
        if sendAt <= Date() { submit() }
    }

    func turnOn() {
        log("ON")
        isOn = true
        speaker.play(.on)
        // Anything that finished while it was off is said now.
        Task { try? await Task.sleep(for: .seconds(0.6)); if !listening { speaker.hold = false } }
    }

    func turnOff() {
        if !request.isEmpty { submit() }
        close()
        speaker.cut()
        (isOn, speaker.hold) = (false, true)
        speaker.play(.off)
        log("OFF")
    }

    /// How long a silence has to last before a request counts as finished. Short questions go at once,
    /// longer requests get time to think, and a sentence left hanging gets the most.
    private static func patience(_ request: String) -> Double {
        let words = request.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "'" }
        let asks = request.hasSuffix("?")
            || ["what", "what's", "who", "who's", "when", "where", "where's", "why", "how", "which", "is", "are", "did", "does", "do"]
                .contains(words.first.map(String.init) ?? "")
        let hanging: Set = ["and", "but", "or", "so", "because", "the", "a", "an", "to", "of", "with", "for", "if", "that",
            "which", "um", "uh", "like", "then", "when", "my", "also", "plus", "basically", "i", "we"]
        if !request.hasSuffix("?"), let last = words.last, hanging.contains(String(last)) { return 5 }
        if words.count <= 2 || (asks && words.count <= 25) { return 0 }
        return min(4, max(1, Double(words.count) / 8)) / (request.hasSuffix("?") ? 2 : 1)
    }

    /// Start collecting a request. Nothing is sent or said until it is finished.
    private func open() {
        (listening, speaker.hold, sendAt) = (true, true, Date() + 8)
    }

    private func close() {
        (listening, speaker.hold, request, continued) = (false, false, "", false)
    }

    private func submit() {
        let (words, wasContinued) = (request, continued)
        close()
        guard !words.isEmpty else { return }
        log("for me: \(words)")
        lastRequest = words
        onLine(true, words)
        send((wasContinued
            ? "(You got the start of this too early. This is the whole request; don't redo anything already done.) " : "") + words)
        // Something added to a running job can't be taken back without stopping the job.
        (continueUntil, hasActed, askedAt) = (Date() + 8, turn != nil, Date())
    }

    /// A spoken answer to something Codex asked. False when it's really a new request.
    private func answer(_ words: String) -> Bool {
        guard let question else { return false }
        self.question = nil
        onLine(true, words)
        if let id = question.answers {
            codex.reply(question.id, ["answers": [id: ["answers": [words]]]])
            close()
            return true
        }
        let short = words.split(separator: " ").count <= 4
        codex.reply(question.id, Self.yesOrNo(words) == true && short ? question.yes : question.no)
        if short { close() }
        owesBell = true
        return short
    }

    /// Silence the reply being spoken, including the part Codex is still writing.
    private func hush() {
        speaker.cut()
        (mutedItem, unsaid) = (item, "")
    }

    private func stop() {
        log("stopping")
        hush()
        close()
        continueUntil = .distantPast
        if let question { codex.reply(question.id, question.no) }
        question = nil
        interrupt()
        speaker.say("Stopped.")
        owesBell = true
    }

    private func interrupt() {
        line = Task { [line] in
            await line?.value  // a request still on its way has to arrive before it can be stopped
            guard let thread, let turn else { return }
            _ = try? await codex.call("turn/interrupt", ["threadId": thread, "turnId": turn])
        }
    }

    // MARK: Codex

    private func send(_ words: String) {
        guard let thread else { return fail("I'm not connected to Codex.") }
        (sending, owesBell) = (true, true)
        let input: [JSON] = [["type": "text", "text": words]]
        line = Task { [line] in
            await line?.value  // one at a time, in the order they were said
            defer { sending = false }
            if let turn, (try? await codex.call(
                "turn/steer", ["threadId": thread, "expectedTurnId": turn, "input": input])) != nil { return }
            do {
                let started = try await codex.call("turn/start", [
                    "threadId": thread, "input": input, "effort": "low", "serviceTier": "fast",
                ])
                let id = (started["turn"] as? JSON)?["id"] as? String
                if id != endedTurn { turn = id }
                // Only now is there something to carry on, and a reason to let go of the one before.
                if Settings.thread != thread { (Settings.thread, Settings.instructions) = (thread, Self.instructions) }
            } catch { fail("That didn't reach Codex. \(error.localizedDescription)") }
        }
    }

    private func happened(_ event: String, _ params: JSON) {
        let item = params["item"] as? JSON, id = item?["id"] as? String ?? params["itemId"] as? String ?? ""
        switch event {
        case "turn/started": turn = (params["turn"] as? JSON)?["id"] as? String
        case "item/started":
            let kind = item?["type"] as? String ?? ""
            if kind == "agentMessage" {
                (self.item, unsaid, isUpdate) = (id, "", item?["phase"] as? String == "commentary")
                if !isUpdate { update = "" }
                if !isOn { speaker.cut() }  // keep only the newest thing to say for when it's on again
            }
            if !["agentMessage", "userMessage", "reasoning", "plan"].contains(kind) {
                log("using \(kind)")
                hasActed = true
            }
        case "item/agentMessage/delta":
            guard id != mutedItem else { return }
            unsaid += params["delta"] as? String ?? ""
            if !isUpdate { Spoken.takeSentences(from: &unsaid).forEach(speak) }
        case "item/completed":
            if id == self.item, id != mutedItem {
                let rest = Spoken.clean(unsaid)  // an update can be nothing but a marker
                if !isUpdate { speak(rest) } else if !rest.isEmpty { update = rest }
                unsaid = ""
            }
        case "turn/completed":
            let ended = params["turn"] as? JSON
            log("turn \(ended?["status"] ?? "")")
            (turn, endedTurn, update) = (nil, ended?["id"] as? String, "")
            if ended?["status"] as? String == "failed" {
                fail("That failed. " + ((ended?["error"] as? JSON)?["message"] as? String ?? ""))
            }
        default: break
        }
    }

    private func speak(_ text: String) {
        let words = Spoken.clean(text)
        guard !words.isEmpty, !words.hasPrefix("IGNORE") else { return }
        onLine(false, words)
        speaker.say(words)
    }

    private func asked(_ id: Any, _ method: String, _ params: JSON) {
        log("asked: \(method)")
        owesBell = true
        switch method {
        case "item/commandExecution/requestApproval", "item/fileChange/requestApproval":
            question = Question(id: id, yes: ["decision": "accept"], no: ["decision": "decline"])
            speak((params["reason"] as? String ?? "Codex wants to make a change on your Mac.") + " Is that okay?")
        case "item/permissions/requestApproval":
            question = Question(id: id, yes: ["permissions": params["permissions"] ?? [:]], no: ["permissions": JSON()])
            speak((params["reason"] as? String ?? "Codex needs more access.") + " Is that okay?")
        case "mcpServer/elicitation/request" where (params["mode"] as? String ?? "").lowercased().hasSuffix("form"):
            question = Question(id: id, yes: ["action": "accept", "content": JSON()], no: ["action": "decline"])
            speak((params["message"] as? String ?? "An app needs your approval.") + " Yes or no?")
        case "mcpServer/elicitation/request":
            codex.reply(id, ["action": "decline"])
            speak("That needs you to approve something on the screen, so I skipped it.")
        case "item/tool/requestUserInput":
            let first = (params["questions"] as? [JSON])?.first
            question = Question(id: id, yes: [:], no: ["answers": JSON()], answers: first?["id"] as? String)
            speak(first?["question"] as? String ?? "What should I do?")
        default: codex.reply(id, [:])
        }
    }

    private func fail(_ words: String) {
        log("failed: \(words)")
        problem = words
        speak(words)
        owesBell = true
        if failed { status = .failed }
    }

    // MARK: Sounds and status

    private func tick() {
        if listening, !userTalking, Date() >= sendAt { submit() }
        let talking = speaker.isTalking, working = (turn != nil || sending) && question == nil
        // Once the reply has started, what they say is an answer to it, not more of the request.
        if !wasTalking, talking { continueUntil = min(continueUntil, Date() + 0.4) }
        wasTalking = talking

        // The hum means it's still working, even right after a spoken update. The single note means it's their turn.
        let quiet = isOn && !speaker.hold && !talking && !listening && !userTalking
        speaker.isHumming = quiet && working
        if quiet, working, !update.isEmpty, Date() > max(askedAt, speaker.quietSince) + 5 {
            onLine(false, update)
            speaker.say(update, softly: true)
            update = ""
        }
        if quiet, !working, owesBell {
            speaker.play(.done)
            owesBell = false
        }
        status = failed ? .failed : muted ? .muted : !isOn ? .off : listening ? .listening : talking ? .speaking
            : working ? .working : .ready
    }
}

// MARK: This Mac

/// Apps opened from Finder don't get the terminal's PATH, so `orca` would be missing.
func loginEnvironment() async -> [String: String] {
    var environment = ProcessInfo.processInfo.environment
    let output = await run(environment["SHELL"] ?? "/bin/zsh", ["-lic", "env"], environment)
    if let path = output.split(separator: "\n").last(where: { $0.hasPrefix("PATH=") }) {
        environment["PATH"] = String(path.dropFirst(5))
    }
    return environment
}

/// The titles of open Orca agents, so speech recognition spells them correctly.
func agentNames(_ environment: [String: String]) async -> [String] {
    let output = await run("/usr/bin/env", ["orca", "agent", "list", "--json"], environment)
    let json = try? JSONSerialization.jsonObject(with: Data(output.utf8)) as? JSON
    let agents = ((json?["result"] as? JSON) ?? json)?["agents"] as? [JSON] ?? []
    let titles = agents.compactMap { $0["title"] as? String }
    return Array(Set(titles.filter { $0.count > 2 && !$0.contains(" ") && $0.allSatisfy(\.isLetter) }))
}

private func run(_ path: String, _ arguments: [String], _ environment: [String: String]) async -> String {
    await Task.detached {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return "" }
        DispatchQueue.global().asyncAfter(deadline: .now() + 10) { if process.isRunning { process.terminate() } }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        return String(decoding: data, as: UTF8.self)
    }.value
}

private let began = Date()
func log(_ message: String) {
    print(String(format: "%7.2f  ", Date().timeIntervalSince(began)) + message)
}
