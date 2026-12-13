import Foundation

/// `status`, `start` and `stop`: commands that observe or control a `swiftvm run` process.
enum ControlCommands {

    // MARK: status

    static func status(_ args: [String]) throws {
        let bundle = try parseArgs(args).bundle()
        if !bundle.isCreated {
            print("not_created")
        } else {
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

    /// Launch `swiftvm run <bundle>` as a detached process: own session, stdin from
    /// /dev/null, stdout and stderr appended to `swiftvm.log`, no inherited descriptors.
    /// `fork` without `exec` is unsafe once Apple frameworks are loaded, hence `posix_spawn`.
    private static func spawnRun(bundle: VMBundle) throws -> pid_t {
        guard let executable = Bundle.main.executablePath else {
            throw CLIError.failure("cannot determine the path of the swiftvm executable")
        }

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        posix_spawn_file_actions_addopen(&fileActions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&fileActions, 1, bundle.logURL.path,
                                         O_WRONLY | O_CREAT | O_APPEND, 0o644)
        posix_spawn_file_actions_adddup2(&fileActions, 1, 2)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        let flags = POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT
            | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF
        posix_spawnattr_setflags(&attributes, Int16(flags))
        var emptyMask = sigset_t()
        sigemptyset(&emptyMask)
        posix_spawnattr_setsigmask(&attributes, &emptyMask)
        var defaultSignals = sigset_t()
        sigfillset(&defaultSignals)
        posix_spawnattr_setsigdefault(&attributes, &defaultSignals)

        let argv: [UnsafeMutablePointer<CChar>?] =
            [strdup(executable), strdup("run"), strdup(bundle.url.path), nil]
        defer { argv.forEach { free($0) } }

        var pid: pid_t = 0
        let rc = posix_spawn(&pid, executable, &fileActions, &attributes, argv, environ)
        guard rc == 0 else {
            throw CLIError.failure("could not launch VM process: \(String(cString: strerror(rc)))")
        }
        return pid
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
