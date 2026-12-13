import CoreFoundation
import Darwin
import Foundation

enum WorkspaceTrust {
    private static let accepted = "hasTrustDialogAccepted"

    struct Update {
        let file: URL
        let previous: Data?
        let contents: Data
        let count: Int

        func validate() throws {
            guard try WorkspaceTrust.read(file) == previous else {
                throw SwitchError("אישורי האמון ביעד השתנו בזמן המעבר.")
            }
        }

        func write() throws {
            let directory = file.deletingLastPathComponent()
            try History.files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let staged = directory.appendingPathComponent(".claude-switch-trust-" + UUID().uuidString)
            let descriptor = Darwin.open(staged.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
            guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { try? History.files.removeItem(at: staged) }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            try handle.write(contentsOf: contents)
            try handle.close()
            try validate()
            guard rename(staged.path, file.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }

    static func prepare(from source: URL?, to target: URL?) throws -> Update? {
        guard let source, let target,
              source.resolvingSymlinksInPath() != target.resolvingSymlinksInPath(),
              let sourceBytes = try read(source) else { return nil }
        let sourceConfig = try decode(sourceBytes)
        let sourceProjects = try projects(in: sourceConfig)
        let home = History.files.homeDirectoryForCurrentUser.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        // Desktop approves a folder independently of whether it has an active session.
        let approved = sourceProjects.compactMap { path, value -> String? in
            guard isAccepted((value as? [String: Any])?[accepted]), path.hasPrefix("/") else { return nil }
            let folder = URL(fileURLWithPath: path)
            guard !home.starts(with: folder.pathComponents), History.isDirectory(folder),
                  folder.standardizedFileURL.resolvingSymlinksInPath().path == path else { return nil }
            return path
        }
        guard !approved.isEmpty else { return nil }

        let previous = try read(target)
        var targetConfig = try previous.map(decode) ?? [:]
        var targetProjects = try projects(in: targetConfig)
        var count = 0
        for path in approved {
            var project: [String: Any] = [:]
            if let entry = targetProjects[path] {
                guard let existing = entry as? [String: Any] else {
                    throw SwitchError("רשומת האמון בפרויקט ביעד אינה תקינה.")
                }
                project = existing
            }
            guard !isAccepted(project[accepted]) else { continue }
            project[accepted] = true
            targetProjects[path] = project
            count += 1
        }
        guard count > 0 else { return nil }
        targetConfig["projects"] = targetProjects
        let contents = try JSONSerialization.data(withJSONObject: targetConfig, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return Update(file: target, previous: previous, contents: contents, count: count)
    }

    private static func read(_ file: URL) throws -> Data? {
        do { return try History.data(file) }
        catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
            return nil
        }
    }

    private static func decode(_ contents: Data) throws -> [String: Any] {
        guard let config = (try? JSONSerialization.jsonObject(with: contents)) as? [String: Any] else {
            throw SwitchError("קובץ אישורי האמון של ‪Claude Code‬ אינו תקין.")
        }
        return config
    }

    private static func projects(in config: [String: Any]) throws -> [String: Any] {
        guard let projects = config["projects"] else { return [:] }
        guard let entries = projects as? [String: Any] else {
            throw SwitchError("רשימת אישורי האמון של ‪Claude Code‬ אינה תקינה.")
        }
        return entries
    }

    private static func isAccepted(_ value: Any?) -> Bool {
        guard let flag = value as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { return false }
        return flag.boolValue
    }
}
