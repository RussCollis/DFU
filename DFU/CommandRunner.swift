import Foundation

/// One event from a running command: a line of output, or its exit status (always last).
nonisolated enum CommandEvent: Sendable {
    case output(String)
    case exit(Int32)
}

/// Runs a command-line tool and streams its combined stdout/stderr as lines.
nonisolated final class CommandRunner: @unchecked Sendable {
    /// Search path for child processes. GUI apps inherit a minimal PATH that misses /usr/local/bin and Homebrew.
    static let searchPath = "/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"

    private let lock = NSLock()
    private var process: Process?

    func stream(_ executable: String,
                _ arguments: [String],
                currentDirectory: URL? = nil) -> AsyncThrowingStream<CommandEvent, Error> {
        AsyncThrowingStream { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            if let currentDirectory { process.currentDirectoryURL = currentDirectory }
            var environment = ProcessInfo.processInfo.environment
            environment["PATH"] = Self.searchPath
            environment["NSUnbufferedIO"] = "YES"
            process.environment = environment

            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            process.standardInput = FileHandle.nullDevice

            // The stream finishes only once both EOF and termination have happened, so no output is lost.
            let state = StreamState()

            pipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                    for line in state.finishOutput() { continuation.yield(.output(line)) }
                    if let status = state.markEOF() { Self.finish(continuation, status) }
                } else {
                    for line in state.append(data) { continuation.yield(.output(line)) }
                }
            }
            process.terminationHandler = { finished in
                if let status = state.markExit(finished.terminationStatus) { Self.finish(continuation, status) }
            }
            continuation.onTermination = { [weak self] reason in
                if case .cancelled = reason { self?.cancel() }
            }

            do {
                try process.run()
                lock.withLock { self.process = process }
            } catch {
                pipe.fileHandleForReading.readabilityHandler = nil
                continuation.finish(throwing: error)
            }
        }
    }

    /// Runs a command to completion and returns its exit status and full output.
    func run(_ executable: String, _ arguments: [String]) async throws -> (status: Int32, output: String) {
        var lines: [String] = []
        var status: Int32 = -1
        for try await event in stream(executable, arguments) {
            switch event {
            case .output(let line): lines.append(line)
            case .exit(let code): status = code
            }
        }
        return (status, lines.joined(separator: "\n"))
    }

    func cancel() {
        lock.withLock {
            if let process, process.isRunning { process.terminate() }
        }
    }

    private static func finish(_ continuation: AsyncThrowingStream<CommandEvent, Error>.Continuation, _ status: Int32) {
        continuation.yield(.exit(status))
        continuation.finish()
    }
}

/// Thread-safe line splitter plus EOF/exit bookkeeping for one process.
nonisolated private final class StreamState: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = Data()
    private var eof = false
    private var exitStatus: Int32?

    // Strips ANSI colour codes; mist and cfgutil both emit them.
    private static let ansi = try? NSRegularExpression(pattern: "\u{1B}\\[[0-9;?]*[A-Za-z]")

    func append(_ data: Data) -> [String] {
        lock.withLock {
            pending.append(data)
            var lines: [String] = []
            // Progress bars rewrite the line with \r, so treat \r as a line break too.
            while let index = pending.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
                let lineData = pending[pending.startIndex..<index]
                pending.removeSubrange(pending.startIndex...index)
                if let line = Self.clean(lineData) { lines.append(line) }
            }
            return lines
        }
    }

    func finishOutput() -> [String] {
        lock.withLock {
            defer { pending.removeAll() }
            return Self.clean(pending).map { [$0] } ?? []
        }
    }

    func markEOF() -> Int32? {
        lock.withLock {
            eof = true
            return exitStatus
        }
    }

    func markExit(_ status: Int32) -> Int32? {
        lock.withLock {
            exitStatus = status
            return eof ? status : nil
        }
    }

    private static func clean(_ data: Data) -> String? {
        var text = String(decoding: data, as: UTF8.self)
        if let ansi {
            text = ansi.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
        }
        text = text.trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : text
    }
}

extension String {
    /// Single-quotes a string for /bin/sh.
    nonisolated var shellQuoted: String {
        "'" + replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
