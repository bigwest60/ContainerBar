import Foundation

// MARK: - Output

struct CLIOutput {
    let exitCode: Int32
    let stdout: Data
    let stderr: String

    var stdoutText: String { String(data: stdout, encoding: .utf8) ?? "" }
    var stderrTrimmed: String { stderr.trimmingCharacters(in: .whitespacesAndNewlines) }
}

struct CLIError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

// MARK: - CLI wrapper

/// Thin async wrapper around the `container` CLI.
/// All app data flows through this type so the app never talks to the
/// container system directly.
final class ContainerCLI: @unchecked Sendable {
    let path: String

    private static let searchPaths = [
        "/opt/homebrew/bin/container",
        "/usr/local/bin/container",
    ]

    static func systemStartArguments(storageFolder: String) throws -> [String] {
        let start = ["system", "start"]
        guard !storageFolder.isEmpty else { return start }
        var isDirectory: ObjCBool = false
        let files = FileManager.default
        guard files.fileExists(atPath: storageFolder, isDirectory: &isDirectory),
              isDirectory.boolValue, files.isWritableFile(atPath: storageFolder) else {
            throw CLIError(message: "Container storage folder is unavailable. Check the drive or choose a writable folder in Settings.")
        }
        return start + ["--app-root", storageFolder]
    }

    init?(path: String) {
        let expanded = (path as NSString).expandingTildeInPath
        guard FileManager.default.isExecutableFile(atPath: expanded) else { return nil }
        self.path = expanded
    }

    /// Resolves the CLI location: user override first, then Homebrew prefixes.
    /// Fast and synchronous — no subprocesses — so it is safe on the main
    /// thread. The slow login-shell last resort lives in
    /// `detectPathViaLoginShell()` and must be called off the main thread.
    static func detectPath(preferred: String?) -> String? {
        if let preferred, !preferred.trimmingCharacters(in: .whitespaces).isEmpty {
            let expanded = (preferred as NSString).expandingTildeInPath
            if FileManager.default.isExecutableFile(atPath: expanded) { return expanded }
        }
        for candidate in searchPaths where FileManager.default.isExecutableFile(atPath: candidate) {
            return candidate
        }
        return nil
    }

    /// Slow last resort: ask a login shell where `container` lives. Bounded
    /// end to end (read timeout, terminate, bounded reap) so a slow or hung
    /// login shell — .zshrc touching a network mount, say — can never wedge
    /// the caller. Must not be called on the main thread.
    static func detectPathViaLoginShell(timeout: TimeInterval = 8) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lc", "command -v container || true"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        do {
            try process.run()
        } catch {
            return nil
        }

        // Read stdout on a background queue so a chatty or hung shell
        // cannot block us; the semaphore only hands off happens-before.
        let output = DispatchSemaphore(value: 0)
        var collected = Data()
        DispatchQueue.global().async {
            collected = pipe.fileHandleForReading.readDataToEndOfFile()
            output.signal()
        }

        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if process.isRunning {
            process.terminate()
            Thread.sleep(forTimeInterval: 0.25)
        }
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
        }
        // Bounded reap: a child blocked in exit can outlive the read.
        let reapDeadline = Date().addingTimeInterval(2)
        while process.isRunning && Date() < reapDeadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        guard output.wait(timeout: .now() + 2) == .success else { return nil }

        let text = String(data: collected, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !text.isEmpty, FileManager.default.isExecutableFile(atPath: text) {
            return text
        }
        return nil
    }

    /// Runs the CLI, draining stdout/stderr concurrently so large outputs
    /// (e.g. the image list) cannot deadlock the pipe buffers.
    func run(_ arguments: [String], timeout: TimeInterval = 20) async throws -> CLIOutput {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CLIOutput, Error>) in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = arguments

            let outPipe = Pipe()
            let errPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = errPipe

            var environment = ProcessInfo.processInfo.environment
            environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
            process.environment = environment

            do {
                try process.run()
            } catch {
                continuation.resume(throwing: CLIError(
                    message: "Failed to launch \(path): \(error.localizedDescription)"
                ))
                return
            }

            DispatchQueue.global(qos: .userInitiated).async {
                var outData = Data()
                var errData = Data()
                let group = DispatchGroup()
                group.enter()
                DispatchQueue.global().async {
                    outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                    group.leave()
                }
                group.enter()
                DispatchQueue.global().async {
                    errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                    group.leave()
                }

                let deadline = Date().addingTimeInterval(timeout)
                while process.isRunning {
                    if Date() > deadline {
                        process.interrupt()
                        Thread.sleep(forTimeInterval: 1)
                        if process.isRunning {
                            process.terminate()
                            Thread.sleep(forTimeInterval: 1)
                        }
                        if process.isRunning {
                            let pid = process.processIdentifier
                            if pid > 0 { kill(pid, SIGKILL) }
                            Thread.sleep(forTimeInterval: 0.5)
                        }
                        break
                    }
                    Thread.sleep(forTimeInterval: 0.05)
                }

                // If a grandchild kept a pipe open, close them so the reads unblock.
                if group.wait(timeout: .now() + 5) == .timedOut {
                    outPipe.fileHandleForReading.closeFile()
                    errPipe.fileHandleForReading.closeFile()
                }
                group.wait()

                // Reap with a bound. Process.waitUntilExit() has been observed
                // to hang forever (lost death notification, e.g. when the child
                // was blocked in a TCC prompt); an unbounded wait here wedges
                // the whole poll loop. Bounded reap + timeout error keeps the
                // poller alive no matter what.
                let reapDeadline = Date().addingTimeInterval(5)
                while process.isRunning && Date() < reapDeadline {
                    Thread.sleep(forTimeInterval: 0.05)
                }
                if process.isRunning {
                    continuation.resume(throwing: CLIError(
                        message: "container \(arguments.first ?? "") timed out after \(Int(timeout))s"
                    ))
                    return
                }

                continuation.resume(returning: CLIOutput(
                    exitCode: process.terminationStatus,
                    stdout: outData,
                    stderr: String(data: errData, encoding: .utf8) ?? ""
                ))
            }
        }
    }

    /// Runs the CLI and requires a zero exit code; returns raw stdout.
    func runJSON(_ arguments: [String], timeout: TimeInterval = 20) async throws -> Data {
        let output = try await run(arguments, timeout: timeout)
        guard output.exitCode == 0 else {
            throw CLIError(message: Self.failureMessage(
                command: arguments,
                stderr: output.stderr,
                stdout: output.stdoutText
            ))
        }
        return output.stdout
    }

    /// Turns CLI failure output into a short, displayable message.
    static func failureMessage(command: [String], stderr: String, stdout: String) -> String {
        var text = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { text = stdout.trimmingCharacters(in: .whitespacesAndNewlines) }
        let lines = text
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("Usage:") }
        let first = lines.first
        let second = lines.count > 1 ? lines[1] : nil
        var message: String
        if let first {
            message = second.map { "\(first) (\($0))" } ?? first
        } else {
            let verb = command.first(where: { !$0.hasPrefix("-") }) ?? "command"
            message = "container \(verb) failed"
        }
        if message.hasPrefix("Error: ") { message = String(message.dropFirst("Error: ".count)) }
        return message
    }
}
