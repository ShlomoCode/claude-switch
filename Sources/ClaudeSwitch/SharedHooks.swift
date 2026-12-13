import Foundation

// Profiles run with their own CLAUDE_CONFIG_DIR, so hooks registered in the
// standard ~/.claude/settings.json would never fire in them. Each opening copies
// the standard hook groups into the profile. The record of what was copied last
// time lets a group deleted from the standard settings leave the profile too,
// while groups the profile added itself stay.
enum SharedHooks {
    typealias Hooks = [String: [NSObject]]

    static func synchronize(from sharedCode: URL, into profileCode: URL, record: URL, backups: URL) throws {
        let source = sharedCode.appendingPathComponent("settings.json")
        let target = profileCode.appendingPathComponent("settings.json")
        guard source.standardizedFileURL != target.standardizedFileURL else { return }

        let shared = try hooks(in: read(source.resolvingSymlinksInPath())?.settings ?? [:])
        let previous = try readRecord(record)
        let existing = try read(target)
        var settings = existing?.settings ?? [:]
        let current = try hooks(in: settings)

        var merged: Hooks = [:]
        for event in Set(current.keys).union(shared.keys).sorted() {
            let wanted = shared[event] ?? []
            let retired = (previous[event] ?? []).filter { !wanted.contains($0) }
            var groups = (current[event] ?? []).filter { !retired.contains($0) }
            groups += wanted.filter { !groups.contains($0) }
            if !groups.isEmpty { merged[event] = groups }
        }

        let files = FileManager.default
        if merged != current {
            settings["hooks"] = merged.isEmpty ? nil : merged
            let content = try encode(settings)
            try files.createDirectory(at: profileCode, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            if let existing {
                let backup = backups.appendingPathComponent(UUID().uuidString, isDirectory: true)
                try files.createDirectory(at: backup, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try existing.data.write(to: backup.appendingPathComponent("settings.json"), options: .withoutOverwriting)
            }
            guard try read(target)?.data == existing?.data else {
                throw SwitchError("ההוקים של החשבון השתנו בזמן פתיחתו. פתח אותו שוב.")
            }
            try content.write(to: target, options: .atomic)
        }
        if shared != previous {
            try files.createDirectory(at: record.deletingLastPathComponent(), withIntermediateDirectories: true,
                                      attributes: [.posixPermissions: 0o700])
            try JSONSerialization.data(withJSONObject: shared, options: [.prettyPrinted, .sortedKeys])
                .write(to: record, options: .atomic)
        }
    }

    private static func read(_ file: URL) throws -> (data: Data, settings: [String: Any])? {
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        try History.validateFile(file)
        let data = try History.data(file)
        return (data, try History.json(data))
    }

    private static func readRecord(_ file: URL) throws -> Hooks {
        guard FileManager.default.fileExists(atPath: file.path) else { return [:] }
        return try parse(History.json(History.data(file)))
    }

    private static func hooks(in settings: [String: Any]) throws -> Hooks {
        guard let value = settings["hooks"] else { return [:] }
        guard let hooks = value as? [String: Any] else {
            throw SwitchError("הגדרת ההוקים אינה תקינה.")
        }
        return try parse(hooks)
    }

    private static func parse(_ hooks: [String: Any]) throws -> Hooks {
        try hooks.mapValues { value in
            guard let groups = value as? [[String: Any]] else {
                throw SwitchError("הגדרת ההוקים אינה תקינה.")
            }
            return groups.map { $0 as NSDictionary }
        }
    }

    private static func encode(_ settings: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys])
    }
}
