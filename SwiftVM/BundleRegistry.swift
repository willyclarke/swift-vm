import CryptoKit
import Foundation

/// Remembers where VM bundles are, so `swiftvm list` can find them: a bundle can be
/// anywhere on disk. The app and the CLI record every bundle they create or use.
///
/// One small file per bundle, named after a hash of its path and holding the path,
/// so processes can record at the same time without a lock. Everything here is best
/// effort: a registry that cannot be written must never stop a VM from running.
struct BundleRegistry {
    let root: URL

    /// `SWIFTVM_BUNDLES_DIR` overrides the directory, for tests.
    init() {
        if let override = ProcessInfo.processInfo.environment["SWIFTVM_BUNDLES_DIR"], !override.isEmpty {
            root = URL(fileURLWithPath: override)
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
            root = support.appendingPathComponent("SwiftVM/bundles")
        }
    }

    /// One spelling per bundle, however its path was typed.
    static func canonicalPath(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    private func entryURL(_ path: String) -> URL {
        let digest = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
        return root.appendingPathComponent(String(digest.prefix(32)))
    }

    func record(_ bundle: URL) {
        let path = Self.canonicalPath(bundle)
        let entry = entryURL(path)
        guard !FileManager.default.fileExists(atPath: entry.path) else { return }
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try? Data(path.utf8).write(to: entry, options: .atomic)
    }

    func forget(_ bundle: URL) {
        try? FileManager.default.removeItem(at: entryURL(Self.canonicalPath(bundle)))
    }

    /// Paths of the recorded bundles that still exist, sorted. Entries whose bundle
    /// is gone are dropped, except on a volume that is not mounted right now.
    func paths() -> [String] {
        let fm = FileManager.default
        var result: [String] = []
        for entry in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            guard let data = try? Data(contentsOf: entry), let path = String(data: data, encoding: .utf8),
                  path.hasPrefix("/") else { continue }
            if fm.fileExists(atPath: path + "/Disk.img") {
                result.append(path)
            } else if !Self.isOnMissingVolume(path) {
                try? fm.removeItem(at: entry)
            }
        }
        return result.sorted()
    }

    private static func isOnMissingVolume(_ path: String) -> Bool {
        let parts = path.split(separator: "/")
        guard parts.count >= 2, parts[0] == "Volumes" else { return false }
        return !FileManager.default.fileExists(atPath: "/Volumes/\(parts[1])")
    }
}
