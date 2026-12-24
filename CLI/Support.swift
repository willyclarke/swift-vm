import Foundation

// MARK: - Exit codes and errors

/// Exit codes of `swiftvm`. The Vagrant plugin depends on these values.
enum ExitCode: Int32 {
    case success = 0
    case failure = 1
    case usage = 2
    /// Not ready yet, retry (e.g. `ip` before the guest has a lease).
    case notReady = 3
    /// Wrong state (e.g. `start` on a running VM).
    case wrongState = 4
}

struct CLIError: Error {
    let code: ExitCode
    let message: String

    static func usage(_ message: String) -> CLIError { CLIError(code: .usage, message: message) }
    static func failure(_ message: String) -> CLIError { CLIError(code: .failure, message: message) }
    static func notReady(_ message: String) -> CLIError { CLIError(code: .notReady, message: message) }
    static func wrongState(_ message: String) -> CLIError { CLIError(code: .wrongState, message: message) }
}

// MARK: - Output

/// Diagnostics go to stderr; stdout carries only machine-readable results.
func logError(_ message: String) {
    FileHandle.standardError.write(Data("swiftvm: \(message)\n".utf8))
}

/// Timestamped stderr line, for the long-running `run` process whose output lands in `swiftvm.log`.
func logEvent(_ message: String) {
    let stamp = ISO8601DateFormatter().string(from: Date())
    FileHandle.standardError.write(Data("\(stamp) \(message)\n".utf8))
}

// MARK: - Argument parsing

struct ParsedArgs {
    var positionals: [String] = []
    var values: [String: String] = [:]
    /// Values of options that may be given more than once, in command-line order.
    var lists: [String: [String]] = [:]
    var flags: Set<String> = []

    /// Exactly one positional argument: the bundle path, resolved against the current directory.
    func bundle() throws -> VMBundle {
        guard positionals.count == 1 else {
            throw CLIError.usage(positionals.isEmpty ? "missing <bundle> path"
                                                     : "expected one <bundle> path, got \(positionals.count) arguments")
        }
        return VMBundle(url: URL(fileURLWithPath: positionals[0]).standardizedFileURL)
    }

    /// A non-negative number of seconds, or `defaultValue` when the option is absent.
    func seconds(_ name: String, default defaultValue: Double) throws -> Double {
        guard let raw = values[name] else { return defaultValue }
        guard let value = Double(raw), value >= 0, value.isFinite else {
            throw CLIError.usage("--\(name) expects a number of seconds, got \"\(raw)\"")
        }
        return value
    }
}

/// Parse `--name value`, `--name=value` and `--flag` options; everything else is positional.
/// `listOptions` take a value like `valueOptions` but may be repeated. `--` ends option parsing.
func parseArgs(_ args: [String], valueOptions: Set<String> = [], listOptions: Set<String> = [],
               flagOptions: Set<String> = []) throws -> ParsedArgs {
    var result = ParsedArgs()
    var i = 0
    var optionsEnded = false
    while i < args.count {
        let arg = args[i]
        i += 1
        if optionsEnded || !arg.hasPrefix("--") || arg == "-" {
            result.positionals.append(arg)
            continue
        }
        if arg == "--" {
            optionsEnded = true
            continue
        }
        var name = String(arg.dropFirst(2))
        var inlineValue: String?
        if let eq = name.firstIndex(of: "=") {
            inlineValue = String(name[name.index(after: eq)...])
            name = String(name[..<eq])
        }
        if valueOptions.contains(name) || listOptions.contains(name) {
            let value: String
            if let inlineValue {
                value = inlineValue
            } else {
                guard i < args.count else { throw CLIError.usage("--\(name) needs a value") }
                value = args[i]
                i += 1
            }
            if listOptions.contains(name) {
                result.lists[name, default: []].append(value)
            } else {
                result.values[name] = value
            }
        } else if flagOptions.contains(name), inlineValue == nil {
            result.flags.insert(name)
        } else {
            throw CLIError.usage("unknown option --\(name)")
        }
    }
    return result
}

// MARK: - Small helpers

/// Poll `condition` every `interval` seconds until it is true or `timeout` passes.
/// Returns whether the condition became true.
func waitUntil(timeout: Double, interval: Double = 0.1, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while true {
        if condition() { return true }
        if Date() >= deadline { return false }
        Thread.sleep(forTimeInterval: interval)
    }
}

func readTrimmed(_ url: URL) -> String? {
    guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
    return text.trimmingCharacters(in: .whitespacesAndNewlines)
}

/// The last `count` lines of a text file, for error messages.
func tail(of url: URL, lines count: Int) -> String {
    guard let text = try? String(contentsOf: url, encoding: .utf8) else { return "" }
    return text.split(separator: "\n", omittingEmptySubsequences: false)
        .suffix(count + 1).joined(separator: "\n")
        .trimmingCharacters(in: .whitespacesAndNewlines)
}

extension VMBundle {
    /// A bundle counts as created once it has a disk image.
    var isCreated: Bool {
        FileManager.default.fileExists(atPath: diskImageURL.path)
    }

    func requireCreated() throws {
        guard isCreated else { throw CLIError.failure("no VM bundle at \(url.path)") }
        // Every command that works on a bundle makes it known to `swiftvm list`.
        BundleRegistry().record(url)
    }
}
