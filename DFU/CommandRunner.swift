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

    /// - Parameter terminal: Run the tool on a pseudo-terminal instead of a pipe. cfgutil and mist only
    ///   send progress live (and draw their progress bars) when they think they're writing to Terminal;
    ///   on a pipe they hold output back in large chunks.
    func stream(_ executable: String,
                _ arguments: [String],
                currentDirectory: URL? = nil,
                terminal: Bool = false) -> AsyncThrowingStream<CommandEvent, Error> {
        AsyncThrowingStream { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            if let currentDirectory { process.currentDirectoryURL = currentDirectory }
            var environment = ProcessInfo.processInfo.environment
            environment["PATH"] = Self.searchPath
            environment["NSUnbufferedIO"] = "YES"
            if terminal { environment["TERM"] = "xterm-256color" }
            process.environment = environment
            process.standardInput = FileHandle.nullDevice

            // The stream finishes only once both EOF and termination have happened, so no output is lost.
            let state = StreamState()
            let deliver: @Sendable (Data) -> Void = { data in
                for line in state.append(data) { continuation.yield(.output(line)) }
            }
            let endOfOutput: @Sendable () -> Void = {
                for line in state.finishOutput() { continuation.yield(.output(line)) }
                if let status = state.markEOF() { Self.finish(continuation, status) }
            }

            var pipe: Pipe?
            var terminalSide: FileHandle?
            var master: Int32 = -1
            var slave: Int32 = -1
            // A wide window so progress bars aren't wrapped or truncated.
            var size = winsize(ws_row: 50, ws_col: 200, ws_xpixel: 0, ws_ypixel: 0)
            if terminal, openpty(&master, &slave, nil, nil, &size) == 0 {
                let handle = FileHandle(fileDescriptor: slave, closeOnDealloc: true)
                process.standardOutput = handle
                process.standardError = handle
                terminalSide = handle
            } else {
                let newPipe = Pipe()
                process.standardOutput = newPipe
                process.standardError = newPipe
                newPipe.fileHandleForReading.readabilityHandler = { handle in
                    let data = handle.availableData
                    if data.isEmpty {
                        handle.readabilityHandler = nil
                        endOfOutput()
                    } else {
                        deliver(data)
                    }
                }
                pipe = newPipe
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
                pipe?.fileHandleForReading.readabilityHandler = nil
                if master >= 0 { close(master) }
                continuation.finish(throwing: error)
                return
            }

            if let terminalSide {
                // Close this process's copy of the terminal side, so reads end (EIO) once the tool exits.
                try? terminalSide.close()
                let fd = master
                DispatchQueue.global(qos: .userInitiated).async {
                    var buffer = [UInt8](repeating: 0, count: 65_536)
                    while true {
                        let count = read(fd, &buffer, buffer.count)
                        if count > 0 {
                            deliver(Data(buffer[0..<count]))
                        } else if count < 0, errno == EINTR {
                            continue
                        } else {
                            break
                        }
                    }
                    close(fd)
                    endOfOutput()
                }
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
