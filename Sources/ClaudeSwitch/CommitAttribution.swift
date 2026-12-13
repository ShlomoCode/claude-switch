import Foundation

enum CommitAttribution {
    // Keys that opening an account rewrites (see SharedHooks too), so restoring a
    // transfer backup keeps their live values instead of reverting them.
    private static let keys = ["attribution", "includeCoAuthoredBy", "hooks"]

    static func synchronize(from sharedCode: URL, into profileCode: URL, backups: URL) throws {
        let source = sharedCode.appendingPathComponent("settings.json")
        let target = profileCode.appendingPathComponent("settings.json")
        guard source.standardizedFileURL != target.standardizedFileURL else { return }

        let shared = try read(source.resolvingSymlinksInPath())?.settings ?? [:]
        let desired = try attribution(in: shared)["commit"] as? String
        let existing = try read(target)
        var settings = existing?.settings ?? [:]
        var attribution = try attribution(in: settings)
        guard attribution["commit"] as? String != desired else { return }

        attribution["commit"] = desired
        settings["attribution"] = attribution.isEmpty ? nil : attribution
        let content = try encode(settings)
        let files = FileManager.default
        try files.createDirectory(at: profileCode, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if let existing {
            let backup = backups.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try files.createDirectory(at: backup, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try existing.data.write(to: backup.appendingPathComponent("settings.json"), options: .withoutOverwriting)
        }
        guard try read(target)?.data == existing?.data else {
            throw SwitchError("הגדרות הקומיטים השתנו בזמן פתיחת החשבון. פתח אותו שוב.")
        }
        try content.write(to: target, options: .atomic)
    }

    private static func read(_ file: URL) throws -> (data: Data, settings: [String: Any])? {
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        try History.validateFile(file)
        let data = try History.data(file)
        return (data, try History.json(data))
    }

    private static func attribution(in settings: [String: Any]) throws -> [String: Any] {
        if settings["attribution"] as? Bool == false {
            return ["commit": "", "pr": "", "sessionUrl": false]
        }
        var fields = settings["attribution"] as? [String: Any] ?? [:]
        guard (settings["attribution"] == nil || settings["attribution"] is [String: Any]),
              fields["commit"] == nil || fields["commit"] is String else {
            throw SwitchError("הגדרת הקרדיט לקומיטים אינה תקינה.")
        }
        if fields["commit"] == nil, fields["pr"] == nil, settings["includeCoAuthoredBy"] as? Bool == false {
            fields["commit"] = ""
            fields["pr"] = ""
        }
        return fields
    }

    static func settingsWithoutAttribution(_ content: Data) throws -> Data {
        var settings = try History.json(content)
        for key in keys { settings.removeValue(forKey: key) }
        return try encode(settings)
    }

    static func restoringSettings(_ saved: Data?, preserving current: Data?) throws -> Data? {
        var settings = try saved.map(History.json) ?? [:]
        let live = try current.map(History.json) ?? [:]
        guard keys.contains(where: { settings[$0] as? NSObject != live[$0] as? NSObject }) else { return saved }
        for key in keys { settings[key] = live[key] }
        return saved == nil && settings.isEmpty ? nil : try encode(settings)
    }

    private static func encode(_ settings: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys])
    }
}
