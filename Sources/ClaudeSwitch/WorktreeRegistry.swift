import CryptoKit
import Foundation

enum WorktreeRegistry {
    struct Update {
        let change: History.Change
        let inserted: [String: Data]
    }

    static func prepare(from registries: [URL], to target: URL, sessions: [[String: Any]]) throws -> Update? {
        let candidates = sessions.filter {
            $0["isArchived"] as? Bool != true && $0["worktreeName"] is String && $0["worktreePath"] is String &&
            $0["branch"] is String && $0["originCwd"] is String
        }
        guard !candidates.isEmpty else { return nil }
        let sources = try registries.filter { $0 != target }.compactMap(read).filter { $0["schemaVersion"] as? Int == 2 }
        guard !sources.isEmpty else { return nil }
        var destination = try read(target) ?? ["schemaVersion": 2]
        guard destination["schemaVersion"] as? Int == 2 else { return nil }
        var existing = destination["worktrees"] as? [String: [String: Any]] ?? [:]
        guard destination["worktrees"] == nil || destination["worktrees"] is [String: [String: Any]] else { return nil }
        var namesByPath: [String: Set<String>] = [:]
        for (name, lease) in existing {
            if let path = canonicalPath(lease["path"] as? String) { namesByPath[path, default: []].insert(name) }
        }
        var usedSessions = Set(existing.values.compactMap { $0["leasedBy"] as? String })
        var checkouts: [String: Set<Checkout>] = [:]
        var gitDirectories: [String: String] = [:]
        var inserted: [String: Data] = [:]
        for session in candidates {
            guard let id = session["sessionId"] as? String, !usedSessions.contains(id),
                  let branch = session["branch"] as? String, !branch.isEmpty,
                  let name = session["worktreeName"] as? String,
                  let path = canonicalPath(session["worktreePath"] as? String),
                  namesByPath[path] == nil || namesByPath[path] == [name],
                  let cwd = canonicalPath(session["cwd"] as? String), cwd == path || cwd.hasPrefix(path + "/"),
                  let origin = canonicalPath(session["originCwd"] as? String),
                  var lease = sources.lazy.compactMap({ ($0["worktrees"] as? [String: [String: Any]])?[name] }).first(where: {
                      $0["name"] as? String == name && $0["leasedBy"] as? String == id &&
                      canonicalPath($0["path"] as? String) == path && $0["branch"] as? String == branch &&
                      canonicalPath($0["baseRepo"] as? String) == origin &&
                      $0["remote"] as? Bool != true && $0["hookBased"] as? Bool != true &&
                      $0["glacier"] == nil &&
                      $0["status"] as? String != "creating"
                  }) else { continue }
            if let pooled = existing[name] {
                guard pooled["leasedBy"] is NSNull, canonicalPath(pooled["path"] as? String) == path,
                      pooled["branch"] as? String == branch, pooled["remote"] as? Bool != true else { continue }
            }
            if checkouts[origin] == nil {
                checkouts[origin] = registeredCheckouts(in: origin)
                gitDirectories[origin] = gitOutput(["rev-parse", "--path-format=absolute", "--git-common-dir"], in: origin)
                    .flatMap { canonicalPath($0.trimmingCharacters(in: .newlines)) }
            }
            guard checkouts[origin]?.contains(Checkout(path: path, branch: branch)) == true,
                  let commonDirectory = gitDirectories[origin],
                  verifyLinkedCheckout(path, in: commonDirectory, branch: branch) else { continue }

            // The original profile still owns the checkout. Claude registers external checkouts as adopted.
            lease["adopted"] = true
            lease.removeValue(forKey: "leaseCleared")
            lease.removeValue(forKey: "creationGrant")
            lease.removeValue(forKey: "autoTrusted")
            existing[name] = lease
            usedSessions.insert(id)
            namesByPath[path] = [name]
            inserted[name] = try digest(lease)
        }
        guard !inserted.isEmpty else { return nil }
        destination["worktrees"] = existing
        let change = History.Change(record: target, metadata: try encode(destination))
        return Update(change: change, inserted: inserted)
    }

    static func undoInsertions(_ inserted: [String: Data], at target: URL, original: Data?) throws {
        guard var current = try? read(target), current["schemaVersion"] as? Int == 2,
              var leases = current["worktrees"] as? [String: [String: Any]] else { return }
        let before = try original.map(History.json)
        let oldLeases = before?["worktrees"] as? [String: [String: Any]] ?? [:]
        var changed = false
        for (name, fingerprint) in inserted {
            if let lease = leases[name], try digest(lease) == fingerprint {
                leases[name] = oldLeases[name]
                changed = true
            }
        }
        guard changed else { return }
        if leases.isEmpty, before?["worktrees"] == nil {
            current.removeValue(forKey: "worktrees")
        } else {
            current["worktrees"] = leases
        }
        if let original, let before, NSDictionary(dictionary: before).isEqual(to: current) {
            try original.write(to: target, options: .atomic)
        } else if original == nil, current.count == 1 {
            try History.files.removeItem(at: target)
        } else {
            try encode(current).write(to: target, options: .atomic)
        }
    }

    private static func digest(_ lease: [String: Any]) throws -> Data {
        try Data(SHA256.hash(data: encode(lease)))
    }

    private static func encode(_ registry: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: registry, options: [.prettyPrinted, .sortedKeys])
    }

    private struct Checkout: Hashable {
        let path: String
        let branch: String
    }

    private static func registeredCheckouts(in repo: String) -> Set<Checkout> {
        guard let output = gitOutput(["worktree", "list", "--porcelain", "-z"], in: repo) else { return [] }
        let fields = output.components(separatedBy: "\0")
        var checkouts: Set<Checkout> = []
        var path: String?
        var branch: String?
        var prunable = false
        for field in fields {
            if field.isEmpty {
                if let path, let branch, !prunable, History.isDirectory(URL(fileURLWithPath: path)) {
                    checkouts.insert(Checkout(path: path, branch: branch))
                }
                path = nil
                branch = nil
                prunable = false
            } else if field.hasPrefix("worktree ") {
                path = canonicalPath(String(field.dropFirst("worktree ".count)))
            } else if field.hasPrefix("branch refs/heads/") {
                branch = String(field.dropFirst("branch refs/heads/".count))
            } else if field == "prunable" || field.hasPrefix("prunable ") {
                prunable = true
            }
        }
        return checkouts
    }

    private static func verifyLinkedCheckout(_ path: String, in commonDirectory: String, branch: String) -> Bool {
        func line(_ file: URL) -> String? {
            guard let bytes = try? History.data(file) else { return nil }
            return String(data: bytes, encoding: .utf8)?.trimmingCharacters(in: .newlines)
        }
        func resolve(_ path: String, from directory: URL) -> String? {
            canonicalPath(URL(fileURLWithPath: path, relativeTo: directory).absoluteURL.path)
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        let backlink = directory.appendingPathComponent(".git")
        guard let pointer = line(backlink), pointer.hasPrefix("gitdir: "),
              let gitPath = resolve(String(pointer.dropFirst("gitdir: ".count)), from: directory) else { return false }
        let gitDirectory = URL(fileURLWithPath: gitPath, isDirectory: true)
        guard let common = line(gitDirectory.appendingPathComponent("commondir")),
              resolve(common, from: gitDirectory) == commonDirectory,
              let recorded = line(gitDirectory.appendingPathComponent("gitdir")),
              resolve(recorded, from: gitDirectory) == backlink.path else { return false }
        return line(gitDirectory.appendingPathComponent("HEAD")) == "ref: refs/heads/" + branch
    }

    private static func gitOutput(_ arguments: [String], in repo: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", repo] + arguments
        process.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func canonicalPath(_ value: String?) -> String? {
        guard let value, value.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: value).resolvingSymlinksInPath().standardizedFileURL.path
    }

    private static func read(_ url: URL) throws -> [String: Any]? {
        guard History.files.fileExists(atPath: url.path) else { return nil }
        return try History.json(History.data(url))
    }
}
