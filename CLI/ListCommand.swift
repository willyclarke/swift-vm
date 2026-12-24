import Foundation

/// `swiftvm list [directory...]`: the VM bundles this Mac knows about, with their state.
enum ListCommand {
    static func main(_ args: [String]) throws {
        let parsed = try parseArgs(args)
        let registry = BundleRegistry()
        var paths = Set(registry.paths())

        // Bundles that nothing has used since the registry exists are found by looking:
        // in the given directories, or else where the app and the docs put them.
        let home = FileManager.default.homeDirectoryForCurrentUser
        let directories = parsed.positionals.isEmpty
            ? [home, home.appendingPathComponent("Swift-VMs")]
            : parsed.positionals.map { URL(fileURLWithPath: $0).standardizedFileURL }
        for directory in directories {
            var isDirectory: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory)
            if !parsed.positionals.isEmpty, !(exists && isDirectory.boolValue) {
                throw CLIError.failure("\(directory.path) is not a directory")
            }
            let children = (try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
            for child in children where VMBundle(url: child).isCreated {
                registry.record(child)
                paths.insert(BundleRegistry.canonicalPath(child))
            }
        }

        for path in paths.sorted() {
            let bundle = VMBundle(url: URL(fileURLWithPath: path))
            print("\(path)\t\(bundle.isRunLocked ? "running" : "stopped")")
        }
    }
}
