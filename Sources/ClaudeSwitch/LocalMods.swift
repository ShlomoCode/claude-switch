import Foundation

enum LocalMods {
    struct Plugin: Equatable {
        let key: String
        let name: String
        let marketplace: URL
    }

    static func pending(from sources: [URL], into target: URL) throws -> [Plugin] {
        let targetSettings = try json(at: target.appendingPathComponent("settings.json"))
        let targetEnabled = targetSettings["enabledPlugins"] as? [String: Bool] ?? [:]
        let targetRegistry = try json(at: target.appendingPathComponent("plugins/installed_plugins.json"))
        let targetPlugins = targetRegistry["plugins"] as? [String: [[String: Any]]] ?? [:]
        var scheduled: Set<String> = []
        var result: [Plugin] = []
        for source in sources where source.standardizedFileURL.path != target.standardizedFileURL.path {
            let settings = try json(at: source.appendingPathComponent("settings.json"))
            let enabled = settings["enabledPlugins"] as? [String: Bool] ?? [:]
            let registry = try json(at: source.appendingPathComponent("plugins/installed_plugins.json"))
            let installed = registry["plugins"] as? [String: [[String: Any]]] ?? [:]
            let marketplaces = try json(at: source.appendingPathComponent("plugins/known_marketplaces.json"))
            for key in enabled.keys.sorted() where enabled[key] == true && targetEnabled[key] != false {
                let parts = key.split(separator: "@", omittingEmptySubsequences: false)
                guard parts.count == 2, parts.allSatisfy({ $0.range(of: #"^[A-Za-z0-9][A-Za-z0-9_-]*$"#, options: .regularExpression) != nil }),
                      installed[key]?.contains(where: { $0["scope"] as? String == "user" }) == true,
                      targetPlugins[key]?.contains(where: { $0["scope"] as? String == "user" }) != true,
                      let market = marketplaces[String(parts[1])] as? [String: Any],
                      let entry = market["source"] as? [String: Any], entry["source"] as? String == "directory",
                      let path = entry["path"] as? String, path.hasPrefix("/") else { continue }
                let folder = URL(fileURLWithPath: path, isDirectory: true)
                let manifest = try json(at: folder.appendingPathComponent(".claude-plugin/marketplace.json"))
                guard manifest["name"] as? String == String(parts[1]),
                      let definitions = manifest["plugins"] as? [[String: Any]],
                      let definition = definitions.first(where: { $0["name"] as? String == String(parts[0]) }),
                      let relative = definition["source"] as? String,
                      isLocalPlugin(relative, manifest: manifest, in: folder),
                      scheduled.insert(key).inserted else { continue }
                result.append(Plugin(key: key, name: String(parts[0]), marketplace: folder))
            }
        }
        return result
    }

    private static func isLocalPlugin(_ source: String, manifest: [String: Any], in folder: URL) -> Bool {
        let metadata = manifest["metadata"] as? [String: Any]
        let pluginRoot = metadata?["pluginRoot"] as? String ?? "."
        let root = source == "." || source.hasPrefix("./") ? "." : pluginRoot
        guard [root, source].allSatisfy({
            !$0.isEmpty && !$0.hasPrefix("/") && !$0.split(separator: "/").contains("..") && !$0.contains("://")
        }) else { return false }
        let marketplace = folder.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let plugin = folder.appendingPathComponent(root).appendingPathComponent(source)
            .standardizedFileURL.resolvingSymlinksInPath().pathComponents
        return plugin.starts(with: marketplace)
    }

    static func install(from sources: [URL], into target: URL) throws -> Int {
        let plugins = try pending(from: sources, into: target)
        if plugins.isEmpty { return 0 }
        let files = FileManager.default
        let cli = [files.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/claude").path,
                   "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
        guard let command = cli.first(where: { files.isExecutableFile(atPath: $0) }) else {
            throw SwitchError("כדי להעביר מודים מקומיים נדרשת התקנה של ‪Claude Code CLI‬.")
        }
        try files.createDirectory(at: target, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for plugin in plugins {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: command)
            process.currentDirectoryURL = target
            var environment = ProcessInfo.processInfo.environment
            environment["CLAUDE_CONFIG_DIR"] = target.path
            process.environment = environment
            process.arguments = ["plugin", "install", plugin.name, "--marketplace", plugin.marketplace.path, "--scope", "user", "--json"]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                throw SwitchError("התקנת המוד ‪\(plugin.key)‬ בפרופיל היעד נכשלה.")
            }
        }
        return plugins.count
    }

    private static func json(at url: URL) throws -> [String: Any] {
        do { return try History.json(History.data(url)) }
        catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError { return [:] }
    }
}
