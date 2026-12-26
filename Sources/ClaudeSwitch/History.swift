import Foundation

// Every profile shares ~/.claude, so a transfer moves only the Desktop records that list conversations;
// the transcripts they point at are already in place.
enum History {
    static let files = FileManager.default

    struct Location {
        let records: URL
        let pinDatabase: URL?
        let worktreeRegistry: URL?

        init(records: URL, pinDatabase: URL? = nil, worktreeRegistry: URL? = nil) {
            self.records = records
            self.pinDatabase = pinDatabase
            self.worktreeRegistry = worktreeRegistry
        }
    }

    struct Result {
        var updated = 0
        var kept = 0
        var restoredPins = 0
        var backup: URL?
    }

    struct Progress: Sendable {
        enum Phase: Sendable { case planning, backingUp, updatingRecords }

        let phase: Phase
        let completed: Int
        let total: Int
    }

    struct Change {
        let record: URL
        let metadata: Data
    }

    static func list(_ directory: URL) throws -> [URL] {
        do {
            return try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        } catch let error as NSError where error.code == NSFileReadNoSuchFileError {
            return []
        }
    }

    static func isDirectory(_ url: URL) -> Bool {
        guard let info = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
        return info.isDirectory == true && info.isSymbolicLink != true
    }

    static func data(_ url: URL) throws -> Data {
        try validateFile(url)
        return try Data(contentsOf: url)
    }

    static func location(_ profile: Profile) throws -> Location {
        try location(desktop: profile.desktop, displayName: profile.name, pinDatabase: profile.pinDatabase)
    }

    static func profileSettings(desktop: URL, displayName: String) throws -> [String: Any] {
        let config = desktop.appendingPathComponent("config.json")
        var delays = [0.05, 0.15, 0.3].makeIterator()
        while true {
            do {
                return try json(data(config))
            } catch let error as CocoaError {
                if error.code == .fileReadUnknown || error.code == .fileReadNoSuchFile, let delay = delays.next() {
                    Thread.sleep(forTimeInterval: delay)
                    continue
                }
                let cause = (error.userInfo[NSUnderlyingErrorKey] as? NSError) ?? (error as NSError)
                throw SwitchError("לא ניתן לקרוא את ‪config.json‬ של ״\(displayName)״. ‪\(cause.localizedDescription) (\(cause.domain) \(cause.code))‬")
            }
        }
    }

    static func location(desktop: URL, displayName: String, pinDatabase: URL? = nil) throws -> Location {
        let settings = try profileSettings(desktop: desktop, displayName: displayName)
        guard let account = settings["lastKnownAccountUuid"] as? String, UUID(uuidString: account) != nil else {
            throw SwitchError("התחבר בתוך ‪Claude‬ בפרופיל ״\(displayName)״.")
        }
        let accountRoot = desktop.appendingPathComponent("claude-code-sessions").appendingPathComponent(account)
        let orgs = try list(accountRoot).filter { UUID(uuidString: $0.lastPathComponent) != nil && isDirectory($0) }
        let org: URL
        if let id = settings["lastKnownOrgUuid"] as? String, UUID(uuidString: id) != nil {
            guard let match = orgs.first(where: { $0.lastPathComponent.caseInsensitiveCompare(id) == .orderedSame }) else {
                throw SwitchError("פתח שיחת ‪Code‬ בסביבת העבודה הפעילה של ״\(displayName)״ כדי ליצור את תיקיית השיחות.")
            }
            org = match
        } else if orgs.count == 1, let only = orgs.first {
            org = only
        } else {
            throw SwitchError(orgs.isEmpty
                ? "פתח שיחת ‪Code‬ אחת בפרופיל ״\(displayName)״ כדי ליצור את תיקיית השיחות."
                : "לפרופיל ״\(displayName)״ יש כמה סביבות עבודה. לא ניתן לזהות איזו מהן פעילה.")
        }
        return Location(records: org, pinDatabase: pinDatabase, worktreeRegistry: desktop.appendingPathComponent("git-worktrees.json"))
    }

    static func json(_ bytes: Data) throws -> [String: Any] {
        guard let value = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
            throw SwitchError("נמצאה רשומת שיחה בפורמט לא מוכר.")
        }
        return value
    }

    static func entries(_ path: URL) throws -> [URL] {
        try list(path).filter { $0.pathExtension == "json" && $0.lastPathComponent.hasPrefix("local_") }
    }

    static func replace(from source: Location, to target: Location, storage: URL = ProfileStore.root,
                        progress: (Progress) -> Void = { _ in }, validate: () throws -> Void = {},
                        pinHelper: PinTransfer.Helper = PinTransfer.runHelper, requireClosed: () throws -> Void) throws -> Result {
        try requireClosed()
        return try withReplacementLock(storage: storage) {
            _ = try recoverLocked(storage: storage, requireClosed: requireClosed)
            try validate()
            return try replaceLocked(from: source, to: target, storage: storage,
                                     progress: progress, validate: validate, pinHelper: pinHelper, requireClosed: requireClosed)
        }
    }

    private static func activity(_ record: [String: Any]) -> Double {
        (record["lastActivityAt"] as? NSNumber)?.doubleValue ?? 0
    }

    private static func replaceLocked(from source: Location, to target: Location, storage: URL,
                                      progress: (Progress) -> Void, validate: () throws -> Void,
                                      pinHelper: PinTransfer.Helper, requireClosed: () throws -> Void) throws -> Result {
        func report(_ phase: Progress.Phase, _ completed: Int, _ total: Int) {
            if completed.isMultiple(of: 64) || completed == total {
                progress(Progress(phase: phase, completed: completed, total: total))
            }
        }
        let clock = ContinuousClock()
        var nextCheckpoint = clock.now
        func checkTransfer() throws {
            try requireClosed()
            try validate()
            nextCheckpoint = clock.now + .milliseconds(75)
        }
        func checkTransferPeriodically() throws {
            if clock.now >= nextCheckpoint { try checkTransfer() }
        }

        let input = source.records.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let output = target.records.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        guard !input.starts(with: output), !output.starts(with: input) else {
            throw SwitchError("פרופיל המקור והיעד חייבים להשתמש בתיקיות נפרדות.")
        }
        let sourceEntries = try entries(source.records)
        guard !sourceEntries.isEmpty else { throw SwitchError("רשימת המקור ריקה. ההחלפה נעצרה.") }
        report(.planning, 0, sourceEntries.count)
        let targetEntries = try entries(target.records)
        let targetNames = Set(targetEntries.map(\.lastPathComponent))
        let sourceNames = Set(sourceEntries.map(\.lastPathComponent))
        let sourceRecords = try sourceEntries.map { file in
            (file: file, metadata: try json(data(file)))
        }
        let archiveIndex = target.records.appendingPathComponent("archived-sessions.idx")
        var existingNames = targetNames
        if files.fileExists(atPath: archiveIndex.path) { existingNames.insert(archiveIndex.lastPathComponent) }

        var changes: [Change] = []
        var transferredSessions: [[String: Any]] = []
        // The target keeps its own copy of a conversation it used more recently, and every conversation the source lacks.
        var keptMetadata: [String: [String: Any]] = [:]
        for name in targetNames.subtracting(sourceNames) {
            keptMetadata[name] = try json(data(target.records.appendingPathComponent(name)))
        }
        for (index, record) in sourceRecords.enumerated() {
            let (file, metadata) = record
            let name = file.lastPathComponent
            guard let key = metadata["sessionId"] as? String, key + ".json" == name else {
                throw SwitchError("נמצאה רשומת מקור לא תקינה. ההחלפה נעצרה לפני שינוי הרשימה.")
            }
            if targetNames.contains(name) {
                let current = try json(data(target.records.appendingPathComponent(name)))
                if activity(current) > activity(metadata) {
                    keptMetadata[name] = current
                    report(.planning, index + 1, sourceRecords.count)
                    continue
                }
            }
            var info = metadata
            // Remote Control links and errors belong to the account that recorded them.
            info["bridgeSessionIds"] = []
            for key in ["error", "errorAt", "priorErrorMark", "startedFromEnvironmentId", "remoteControlFollowsStarter"] {
                info.removeValue(forKey: key)
            }
            if let parent = info["forkedFromSessionId"] as? String, !parent.hasPrefix("local_") {
                info.removeValue(forKey: "forkedFromSessionId")
            }
            changes.append(Change(record: target.records.appendingPathComponent(name),
                                  metadata: try JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys])))
            transferredSessions.append(info)
            report(.planning, index + 1, sourceRecords.count)
        }
        let archived = (transferredSessions + Array(keptMetadata.values))
            .filter { $0["isArchived"] as? Bool == true }
            .compactMap { $0["sessionId"] as? String }.sorted()
        if !archived.isEmpty || files.fileExists(atPath: archiveIndex.path) {
            changes.append(Change(record: archiveIndex,
                metadata: try JSONSerialization.data(withJSONObject: ["v": 1, "archived": archived], options: [.sortedKeys])))
        }
        let worktrees: WorktreeRegistry.Update?
        if let input = source.worktreeRegistry, let output = target.worktreeRegistry {
            worktrees = try WorktreeRegistry.prepare(from: [input], to: output, sessions: transferredSessions)
        } else {
            worktrees = nil
        }
        if let worktrees {
            changes.append(worktrees.change)
        }
        let sessionIDs = Set(sourceNames.map { String($0.dropLast(".json".count)) })
        let notes = try missingNotes(from: source, to: target, sessions: sessionIDs)
        let pins = try PinTransfer.prepare(from: source.pinDatabase, to: target.pinDatabase,
                                           sessionIDs: sessionIDs.sorted(),
                                           storage: storage, indexedDatabase: target.pinDatabase.map {
                                               $0.deletingLastPathComponent().deletingLastPathComponent()
                                                   .appendingPathComponent("IndexedDB/https_claude.ai_0.indexeddb.leveldb", isDirectory: true)
                                           }, replacedIDs: Set(sourceNames.union(targetNames)
                                               .filter { keptMetadata[$0] == nil }.map { String($0.dropLast(".json".count)) }),
                                           run: pinHelper)
        defer { pins?.cleanUp() }
        try checkTransfer()
        let backup = storage.appendingPathComponent("Backups").appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: backup, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var retainBackup = false
        defer { if !retainBackup { try? files.removeItem(at: backup) } }
        changes = try changes.filter {
            try !existingNames.contains($0.record.lastPathComponent) || data($0.record) != $0.metadata
        }
        var previousFiles = Set(changes.map(\.record).filter { files.fileExists(atPath: $0.path) })
        var affected = Set(changes.map(\.record))
        affected.formUnion(notes.keys)
        if let pins {
            try pins.validate()
            guard affected.isDisjoint(with: pins.affected) else {
                throw SwitchError("קובץ נעיצות חופף לקובץ שיחה ביעד.")
            }
            affected.formUnion(pins.affected)
            previousFiles.formUnion(pins.previousFiles)
        }
        var savedNames: [URL: String] = [:]
        var savedVersions: [URL: FileVersion] = [:]
        report(.backingUp, 0, previousFiles.count)
        for (index, old) in sortedPaths(previousFiles).enumerated() {
            let name = String(index)
            let snapshot = backup.appendingPathComponent(name)
            try copyFile(from: old, to: snapshot, toNewPath: true)
            savedNames[old] = name
            savedVersions[old] = try fileVersion(snapshot, digest: true)
            report(.backingUp, index + 1, previousFiles.count)
        }
        let manifest = savedNames.sorted(by: { $0.value < $1.value }).map { ["file": $0.key.path, "backup": $0.value] }
        try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted])
            .write(to: backup.appendingPathComponent("manifest.json"), options: .atomic)
        var result = Result()
        result.backup = backup

        let journal = ReplacementJournal(backup: backup, files: sortedPaths(affected).map {
            ReplacementJournal.File(destination: $0, savedName: savedNames[$0], savedVersion: savedVersions[$0],
                                    insertedWorktrees: $0 == worktrees?.change.record ? worktrees?.inserted : nil)
        })
        do {
            try checkTransfer()
            try JSONEncoder().encode(journal).write(to: backup.appendingPathComponent("Recovery.json"), options: .atomic)
            try savePending(journal, storage: storage)
            retainBackup = true
        } catch {
            throw ReplacementFailure(backup: backup, destinationRestored: true, reason: error.localizedDescription)
        }
        var mutated: Set<URL> = []
        do {
            let total = changes.count + notes.count
            report(.updatingRecords, 0, total)
            for (index, change) in changes.enumerated() {
                try checkTransferPeriodically()
                if change.record.deletingLastPathComponent().path != target.records.path {
                    try files.createDirectory(at: change.record.deletingLastPathComponent(), withIntermediateDirectories: true)
                }
                try change.metadata.write(to: change.record, options: .atomic)
                mutated.insert(change.record)
                report(.updatingRecords, index + 1, total)
            }
            for (index, note) in notes.enumerated() {
                try checkTransferPeriodically()
                try files.createDirectory(at: note.key.deletingLastPathComponent(), withIntermediateDirectories: true,
                                          attributes: [.posixPermissions: 0o700])
                try files.copyItem(at: note.value, to: note.key)
                mutated.insert(note.key)
                report(.updatingRecords, changes.count + index + 1, total)
            }
            if let pins {
                try checkTransfer()
                try pins.write { mutated.insert($0) }
                result.restoredPins = pins.count
            }
            try checkTransfer()
            let committed = try journal.files.map { try $0.destinationVersion() }
            try JSONEncoder().encode(committed).write(to: backup.appendingPathComponent("Completed.json"), options: .atomic)
            try clearPending(storage: storage)
        } catch {
            let stopReason = error.localizedDescription
            let destinationRestored: Bool
            do {
                try journal.restore(only: mutated, requireClosed: requireClosed)
                try clearPending(storage: storage)
                destinationRestored = true
            } catch {
                destinationRestored = false
            }
            throw ReplacementFailure(backup: backup, destinationRestored: destinationRestored, reason: stopReason)
        }
        result.updated = transferredSessions.count
        result.kept = keptMetadata.count
        return result
    }

    private static func sortedPaths(_ urls: Set<URL>) -> [URL] {
        urls.map { (url: $0, path: $0.path) }.sorted { $0.path < $1.path }.map(\.url)
    }
}
