import Foundation

typealias JSON = [String: Any]

/// Keeps one `codex app-server` running and exchanges its JSON lines.
@MainActor final class Codex {
    struct Failure: LocalizedError { let errorDescription: String? }

    var onEvent: (_ method: String, _ params: JSON) -> Void = { _, _ in }
    /// Codex is asking for something and waits until `reply` is called with the same id.
    var onRequest: (_ id: Any, _ method: String, _ params: JSON) -> Void = { _, _, _ in }
    var onExit: () -> Void = {}

    private let process = Process(), stdin = Pipe(), stdout = Pipe()
    private var calls: [Int: CheckedContinuation<JSON, Error>] = [:]
    private var lastID = 0
    private var partialLine = Data()

    func start(environment: [String: String]) throws {
        let folders = (environment["PATH"] ?? "").split(separator: ":").map(String.init) + [
            "/opt/homebrew/bin", "/usr/local/bin", NSHomeDirectory() + "/.local/bin",
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS",
        ]
        guard let path = folders.map({ $0 + "/codex" }).first(where: FileManager.default.isExecutableFile)
        else { throw Failure(errorDescription: "I can't find Codex on this Mac. Install the ChatGPT app, then reopen me.") }

        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["app-server"]
        process.environment = environment
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in Task { @MainActor in self.ended() } }
        stdout.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            DispatchQueue.main.async { MainActor.assumeIsolated { self.receive(data) } }
        }
        try process.run()
    }

    func stop() { process.terminationHandler = nil; process.terminate() }

    func call(_ method: String, _ params: JSON) async throws -> JSON {
        lastID += 1
        let id = lastID
        return try await withCheckedThrowingContinuation {
            calls[id] = $0
            send(["id": id, "method": method, "params": params])
        }
    }

    func notify(_ method: String) { send(["method": method]) }
    func reply(_ id: Any, _ result: JSON) { send(["id": id, "result": result]) }

    private func send(_ message: JSON) {
        guard process.isRunning, var line = try? JSONSerialization.data(withJSONObject: message) else { return }
        line.append(10)
        try? stdin.fileHandleForWriting.write(contentsOf: line)
    }

    private func receive(_ data: Data) {
        partialLine.append(data)
        while let end = partialLine.firstIndex(of: 10) {
            let line = partialLine[..<end]
            partialLine = Data(partialLine[(end + 1)...])
            guard let message = try? JSONSerialization.jsonObject(with: line) as? JSON else { continue }
            let params = message["params"] as? JSON ?? [:]
            if let method = message["method"] as? String {
                if let id = message["id"] { onRequest(id, method, params) } else { onEvent(method, params) }
            } else if let id = message["id"] as? Int, let call = calls.removeValue(forKey: id) {
                if let error = message["error"] as? JSON {
                    call.resume(throwing: Failure(errorDescription: error["message"] as? String))
                } else {
                    call.resume(returning: message["result"] as? JSON ?? [:])
                }
            }
        }
    }

    private func ended() {
        calls.values.forEach { $0.resume(throwing: Failure(errorDescription: "Codex stopped.")) }
        calls = [:]
        onExit()
    }
}
