import Foundation

/// `status`, `start` and `stop`: commands that observe or control a `swiftvm run` process.
enum ControlCommands {

    // MARK: status

    static func status(_ args: [String]) throws {
        let bundle = try parseArgs(args).bundle()
        if !bundle.isCreated {
            print("not_created")
        } else {
            BundleRegistry().record(bundle.url)
            print(bundle.isRunLocked ? "running" : "stopped")
        }
    }

    // MARK: start

    static func start(_ args: [String]) throws {
        let parsed = try parseArgs(args, valueOptions: ["timeout"])
        let bundle = try parsed.bundle()
        let timeout = try parsed.seconds("timeout", default: 30)
        try bundle.requireCreated()
        if bundle.isRunLocked {
            throw CLIError.wrongState("\(bundle.url.path) is already running")
        }

        // Leftovers from a process that was killed; the child writes fresh ones.
        try? FileManager.default.removeItem(at: bundle.stateURL)
        appendLogHeader(bundle)

        let pid = try spawnRun(bundle: bundle)

        var exitStatus: Int32 = 0
        var childExited = false
        let started = waitUntil(timeout: timeout) {
            if waitpid(pid, &exitStatus, WNOHANG) == pid {
                childExited = true
                return true
            }
            return readTrimmed(bundle.stateURL) == "running"
                && readTrimmed(bundle.pidURL) == String(pid)
        }

        if childExited {
            let code = exitCode(fromWaitStatus: exitStatus)
            let details = tail(of: bundle.logURL, lines: 10)
            if code == ExitCode.wrongState.rawValue {
                throw CLIError.wrongState("\(bundle.url.path) is already running")
            }
            throw CLIError.failure("VM process exited (status \(code)) before the VM was running. "
                                   + "Last lines of \(bundle.logURL.path):\n\(details)")
        }
        guard started else {
            // Do not leave a half-started VM behind.
            kill(pid, SIGKILL)
            _ = waitpid(pid, &exitStatus, 0)
            throw CLIError.failure("timed out after \(formatSeconds(timeout)) waiting for the VM to start; "
                                   + "see \(bundle.logURL.path)")
        }
        logError("started \(bundle.url.path) (pid \(pid))")
    }

    /// Launch `swiftvm run <bundle>` as a detached process, with its output appended
    /// to `swiftvm.log`.
    private static func spawnRun(bundle: VMBundle) throws -> pid_t {
        guard let executable = Bundle.main.executablePath else {
            throw CLIError.failure("cannot determine the path of the swiftvm executable")
        }
        do {
            return try DetachedProcess.spawn(executable: executable,
                                             arguments: ["run", bundle.url.path],
                                             logPath: bundle.logURL.path)
        } catch {
            throw CLIError.failure("could not launch VM process: \(error.localizedDescription)")
        }
    }

    private static func appendLogHeader(_ bundle: VMBundle) {
        let line = "--- swiftvm \(CLIVersion.string) start \(ISO8601DateFormatter().string(from: Date())) ---\n"
        if let handle = try? FileHandle(forWritingTo: bundle.logURL) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        } else {
            try? line.write(to: bundle.logURL, atomically: false, encoding: .utf8)
        }
    }

    // MARK: stop

    static func stop(_ args: [String]) throws {
        let parsed = try parseArgs(args, valueOptions: ["timeout"], flagOptions: ["force"])
        let bundle = try parsed.bundle()
        let timeout = try parsed.seconds("timeout", default: 60)
        try bundle.requireCreated()

        guard bundle.isRunLocked else {
            logError("\(bundle.url.path) is already stopped")
            return
        }
        // `run` writes its pid right after taking the lock; allow for that gap.
        var pid: pid_t?
        _ = waitUntil(timeout: 2) {
            pid = readTrimmed(bundle.pidURL).flatMap { pid_t($0) }
            return pid != nil || !bundle.isRunLocked
        }
        guard bundle.isRunLocked else { return }
        guard let pid, pid > 0 else {
            throw CLIError.failure("\(bundle.url.path) is running but has no readable \(bundle.pidURL.lastPathComponent)")
        }
        let stopped = { !bundle.isRunLocked }

        if !parsed.flags.contains("force") {
            logError("asking guest to shut down (timeout \(formatSeconds(timeout)))")
            kill(pid, SIGTERM)
            if waitUntil(timeout: timeout, interval: 0.25, stopped) { return }
            logError("guest did not shut down in time; powering off")
        }
        kill(pid, SIGUSR1)
        if waitUntil(timeout: 10, interval: 0.25, stopped) { return }
        logError("VM process \(pid) did not exit; killing it")
        kill(pid, SIGKILL)
        if waitUntil(timeout: 5, interval: 0.25, stopped) { return }
        throw CLIError.failure("VM process \(pid) is still running")
    }

    // MARK: helpers

    /// Decode a `waitpid` status (the `WIFEXITED`/`WEXITSTATUS` macros are not imported into Swift).
    private static func exitCode(fromWaitStatus status: Int32) -> Int32 {
        let signal = status & 0x7f
        return signal == 0 ? (status >> 8) & 0xff : 128 + signal
    }

    private static func formatSeconds(_ s: Double) -> String {
        s == s.rounded() ? "\(Int(s)) s" : "\(s) s"
    }
}
