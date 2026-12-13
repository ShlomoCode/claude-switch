import Foundation
import CryptoKit

enum History {
    static let files = FileManager.default

    struct Location {
        let records: URL
        let projects: URL
        let trustConfig: URL?
        let pinDatabase: URL?
        let worktreeRegistry: URL?

        init(records: URL, projects: URL, trustConfig: URL? = nil, pinDatabase: URL? = nil, worktreeRegistry: URL? = nil) {
            self.records = records
            self.projects = projects
            self.trustConfig = trustConfig
            self.pinDatabase = pinDatabase
            self.worktreeRegistry = worktreeRegistry
        }
    }

    struct Result {
        var updated = 0
        var skipped = 0
        var kept = 0
        var trustedWorkspaces = 0
        var restoredPins = 0
        var backup: URL?
    }

    struct Progress: Sendable {
        enum Phase: Sendable { case planning, backingUp, copying, updatingRecords, removing }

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
        try location(desktop: profile.desktop, code: profile.code, displayName: profile.name,
                     trustConfig: profile.trustConfig, pinDatabase: profile.pinDatabase)
    }

    static func location(desktop: URL, code: URL, displayName: String, trustConfig: URL? = nil,
                         pinDatabase: URL? = nil) throws -> Location {
        let settings = try json(data(desktop.appendingPathComponent("config.json")))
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
        // The first transfer can create this directory while the endpoint is being revalidated.
        return Location(records: org, projects: code.appendingPathComponent("projects", isDirectory: true),
                        trustConfig: trustConfig, pinDatabase: pinDatabase, worktreeRegistry: desktop.appendingPathComponent("git-worktrees.json"))
    }

    static func json(_ bytes: Data) throws -> [String: Any] {
        guard let value = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
            throw SwitchError("נמצאה רשומת שיחה בפורמט לא מוכר.")
        }
        return value
    }

    static func slug(_ path: String) -> String {
        path.precomposedStringWithCanonicalMapping.replacingOccurrences(of: "[^a-zA-Z0-9]", with: "-", options: .regularExpression)
    }

    static func transcripts(in projects: URL) throws -> [String: [URL]] {
        var result: [String: [URL]] = [:]
        for dir in try list(projects).filter(isDirectory) {
            for file in try list(dir) where file.pathExtension == "jsonl" {
                let id = file.deletingPathExtension().lastPathComponent
                if UUID(uuidString: id) != nil { result[id, default: []].append(file) }
            }
        }
        return result
    }

    static func newest(_ urls: [URL], preferredProject: URL) throws -> (URL, Data)? {
        var winner: (URL, Data)?
        for url in urls {
            let bytes = try data(url)
            if let (_, current) = winner {
                if current.prefix(bytes.count) == bytes {
                    if current.count == bytes.count, url.deletingLastPathComponent().path == preferredProject.path {
                        winner = (url, bytes)
                    }
                    continue
                }
                guard bytes.prefix(current.count) == current else { return nil }
            }
            winner = (url, bytes)
        }
        return winner
    }

    /// True when every byte of `prefix` starts `file`, read in chunks so large transcripts are not loaded whole.
    static func isPrefix(_ prefix: URL, of file: URL) throws -> Bool {
        try validateFile(prefix)
        try validateFile(file)
        let prefixSize = try files.attributesOfItem(atPath: prefix.path)[.size] as? Int ?? 0
        let fileSize = try files.attributesOfItem(atPath: file.path)[.size] as? Int ?? 0
        guard prefixSize <= fileSize else { return false }
        let a = try FileHandle(forReadingFrom: prefix)
        defer { try? a.close() }
        let b = try FileHandle(forReadingFrom: file)
        defer { try? b.close() }
        var remaining = prefixSize
        while remaining > 0 {
            let count = min(remaining, 1 << 20)
            guard let x = try a.read(upToCount: count), let y = try b.read(upToCount: count),
                  x.count == count, x == y else { return false }
            remaining -= count
        }
        return true
    }

    static func entries(_ path: URL) throws -> [URL] {
        try list(path).filter { $0.pathExtension == "json" && $0.lastPathComponent.hasPrefix("local_") }
    }

    static func sidecars(_ root: URL, into destination: URL) throws -> [(URL, URL)] {
        if files.fileExists(atPath: root.path), !isDirectory(root) {
            throw SwitchError("תיקיית הקבצים הנלווים אינה תיקייה מקומית רגילה.")
        }
        var pairs: [(URL, URL)] = []
        for item in try list(root) {
            let target = destination.appendingPathComponent(item.lastPathComponent)
            if isDirectory(item) {
                pairs += try sidecars(item, into: target)
            } else {
                try validateFile(item)
                pairs.append((item, target))
            }
        }
        return pairs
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

        let inputs = [source.records, source.projects].map { $0.resolvingSymlinksInPath().standardizedFileURL.pathComponents }
        let outputs = [target.records, target.projects].map { $0.resolvingSymlinksInPath().standardizedFileURL.pathComponents }
        let overlaps = inputs.contains { input in
            outputs.contains { output in input.starts(with: output) || output.starts(with: input) }
        }
        guard !overlaps else {
            throw SwitchError("פרופיל המקור והיעד חייבים להשתמש בתיקיות נפרדות.")
        }
        let sourceEntries = try entries(source.records)
        guard !sourceEntries.isEmpty else { throw SwitchError("רשימת המקור ריקה. ההחלפה נעצרה.") }
        report(.planning, 0, sourceEntries.count)
        let targetEntries = try entries(target.records)
        let protected = try transcriptsInOtherOrganizations(target)
        let protectedIDs = Set(protected.map { $0.deletingPathExtension().lastPathComponent })
        var existingNames = Set(targetEntries.map(\.lastPathComponent))
        let input = try transcripts(in: source.projects)
        let sourceRecords = try sourceEntries.map { file in
            (file: file, metadata: try json(data(file)))
        }
        let archiveIndex = target.records.appendingPathComponent("archived-sessions.idx")
        if files.fileExists(atPath: archiveIndex.path) { existingNames.insert(archiveIndex.lastPathComponent) }
        var projectsByTranscript: [String: Set<String>] = [:]
        for record in sourceRecords {
            guard let id = record.metadata["cliSessionId"] as? String,
                  let workspace = record.metadata["cwd"] as? String, workspace.hasPrefix("/") else { continue }
            projectsByTranscript[id, default: []].insert(workspace)
        }

        var result = Result()
        var changes: [Change] = []
        var copies: [URL: URL] = [:]
        var retireFiles: Set<URL> = []
        var missingTranscripts: Set<URL> = []
        var workspaceFolders: Set<URL> = []
        var unchangedWorkspaces: Set<String> = []
        var incomingTranscripts: Set<String> = []
        var transferredSessions: [[String: Any]] = []
        // Target records that stay as they are: the source never had them, or the target holds turns the source lacks.
        // The source is only read, so whatever it has survives anyway; only target-only data can be lost here.
        var keptRecords: Set<String> = []
        let sourceCode = source.projects.deletingLastPathComponent()
        let targetCode = target.projects.deletingLastPathComponent()
        let sourceSessionRoot = source.records.deletingLastPathComponent().deletingLastPathComponent()
        let ownedDirectories = sourceSessionRoot.lastPathComponent == "claude-code-sessions"
            ? [sourceCode, sourceSessionRoot.deletingLastPathComponent()] : [sourceCode]
        let privateRoots = ownedDirectories
            .map { $0.resolvingSymlinksInPath().standardizedFileURL.pathComponents }
        func isPortable(_ folder: URL) -> Bool {
            let path = folder.resolvingSymlinksInPath().standardizedFileURL.pathComponents
            return !privateRoots.contains { path.starts(with: $0) }
        }

        for (index, record) in sourceRecords.enumerated() {
            let (file, metadata) = record
            var info = metadata
            let targetRecord = target.records.appendingPathComponent(file.lastPathComponent)
            guard let key = info["sessionId"] as? String, key + ".json" == file.lastPathComponent,
                  let original = info["cwd"] as? String, original.hasPrefix("/") else {
                throw SwitchError("נמצאה רשומת מקור לא תקינה. ההחלפה נעצרה לפני שינוי הרשימה.")
            }

            let transcriptID = info["cliSessionId"] as? String
            let transcriptWorkspaces = transcriptID.flatMap { projectsByTranscript[$0] } ?? []
            var cwd = URL(fileURLWithPath: original)
            if !isDirectory(cwd) || !isPortable(cwd) {
                if let origin = info["originCwd"] as? String, origin.hasPrefix("/"),
                   isDirectory(URL(fileURLWithPath: origin)),
                   isPortable(URL(fileURLWithPath: origin)),
                   !transcriptWorkspaces.contains(origin) {
                    cwd = URL(fileURLWithPath: origin)
                } else {
                    let digest = SHA256.hash(data: Data(original.utf8)).prefix(10).map { String(format: "%02x", $0) }.joined()
                    cwd = storage.appendingPathComponent("Recovered Workspaces").appendingPathComponent(digest)
                    workspaceFolders.insert(cwd)
                    info["originCwd"] = cwd.path
                }
                info["cwd"] = cwd.path
            }

            if !workspaceFolders.contains(cwd), info["isArchived"] as? Bool != true {
                unchangedWorkspaces.insert(cwd.path)
            }

            if let id = info["cliSessionId"] as? String, UUID(uuidString: id) != nil {
                let candidates = input[id] ?? []
                let preferred = source.projects.appendingPathComponent(slug(original))
                let workspaces = projectsByTranscript[id] ?? []
                let chosen: URL?
                if workspaces.count > 1 {
                    // A shared UUID identifies separate conversations by project, even if one file is missing.
                    guard Set(workspaces.map(slug)).count == workspaces.count else {
                        throw SwitchError("לשיחה \(key) נמצאו תיקיות פרויקט שממופות לאותו נתיב תמלול.")
                    }
                    chosen = candidates.first { $0.deletingLastPathComponent().lastPathComponent == preferred.lastPathComponent }
                } else if let exact = candidates.first(where: { $0.deletingLastPathComponent().lastPathComponent == preferred.lastPathComponent }) {
                    chosen = exact
                } else if candidates.count <= 1 {
                    chosen = candidates.first
                } else {
                    guard let latest = try newest(candidates, preferredProject: preferred)?.0 else {
                        throw SwitchError("נמצאו תמלולי מקור סותרים לשיחה \(key). ההחלפה נעצרה לפני שינוי הרשימה.")
                    }
                    chosen = latest
                }
                let project = target.projects.appendingPathComponent(slug(cwd.path))
                let transcript = project.appendingPathComponent(id + ".jsonl")
                let companionFolder = project.appendingPathComponent(id)
                let oldCompanions = try sidecars(companionFolder, into: companionFolder).map { $0.1 }
                if let chosen {
                    if files.fileExists(atPath: transcript.path), try !isPrefix(transcript, of: chosen) {
                        keptRecords.insert(file.lastPathComponent)
                        report(.planning, index + 1, sourceRecords.count)
                        continue
                    }
                    incomingTranscripts.insert(transcript.path)
                    try validateFile(chosen)
                    let companions = try sidecars(chosen.deletingLastPathComponent().appendingPathComponent(id),
                                                  into: companionFolder)
                    let currentCompanions = Set(companions.map { $0.1 })
                    retireFiles.formUnion(oldCompanions.filter { !currentCompanions.contains($0) })
                    for (src, dst) in [(chosen, transcript)] + companions {
                        if let planned = copies[dst], planned != src, try data(planned) != data(src) {
                            throw SwitchError("שתי רשומות מקור מפנות לתוכן שונה באותו נתיב יעד.")
                        }
                        copies[dst] = src
                    }
                } else {
                    result.skipped += 1
                    missingTranscripts.insert(transcript)
                    if files.fileExists(atPath: transcript.path) { retireFiles.insert(transcript) }
                    retireFiles.formUnion(oldCompanions)
                }
            } else {
                result.skipped += 1
            }

            if let id = info["cliSessionId"] as? String, UUID(uuidString: id) != nil, !protectedIDs.contains(id) {
                for folder in ["file-history", "tasks"] {
                    let relative = folder + "/" + id
                    let fromDirectory = sourceCode.appendingPathComponent(relative, isDirectory: true)
                    let toDirectory = targetCode.appendingPathComponent(relative, isDirectory: true)
                    let incoming = try sidecars(fromDirectory, into: toDirectory)
                    let incomingPaths = Set(incoming.map { $0.1.path })
                    retireFiles.formUnion(try sidecars(toDirectory, into: toDirectory).map { $0.1 }
                        .filter { !incomingPaths.contains($0.path) })
                    for (source, destination) in incoming {
                        copies[destination] = source
                    }
                }
            }

            info["bridgeSessionIds"] = []
            for key in ["error", "errorAt", "priorErrorMark", "startedFromEnvironmentId", "remoteControlFollowsStarter"] {
                info.removeValue(forKey: key)
            }
            if let parent = info["forkedFromSessionId"] as? String, !parent.hasPrefix("local_") {
                info.removeValue(forKey: "forkedFromSessionId")
            }
            changes.append(Change(record: targetRecord, metadata: try JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys])))
            transferredSessions.append(info)
            report(.planning, index + 1, sourceRecords.count)
        }
        let sourceNames = Set(sourceEntries.map(\.lastPathComponent))
        keptRecords.formUnion(targetEntries.map(\.lastPathComponent).filter { !sourceNames.contains($0) })
        var keptMetadata: [String: [String: Any]] = [:]
        for name in keptRecords {
            let url = target.records.appendingPathComponent(name)
            if files.fileExists(atPath: url.path) { keptMetadata[name] = try json(data(url)) }
        }
        let keptTranscripts = Set(keptMetadata.values.compactMap { transcriptURL($0, target.projects) })
        let archived = (sourceRecords.map { (name: $0.file.lastPathComponent, metadata: $0.metadata) }
            .filter { !keptRecords.contains($0.name) } + keptMetadata.map { (name: $0.key, metadata: $0.value) })
            .filter { $0.metadata["isArchived"] as? Bool == true }
            .map { String($0.name.dropLast(".json".count)) }.sorted()
        if !archived.isEmpty || files.fileExists(atPath: archiveIndex.path) {
            changes.append(Change(record: archiveIndex,
                metadata: try JSONSerialization.data(withJSONObject: ["v": 1, "archived": archived], options: [.sortedKeys])))
        }
        for workspace in unchangedWorkspaces {
            let relative = slug(workspace) + "/memory"
            let memory = source.projects.appendingPathComponent(relative, isDirectory: true)
            let destination = target.projects.appendingPathComponent(relative, isDirectory: true)
            for (source, target) in try sidecars(memory, into: destination) where source.pathExtension == "md" {
                copies[target] = source
            }
        }
        let preferences = try portablePreferences(from: sourceCode, to: targetCode)
        if let preferences {
            changes.append(preferences)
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

        guard missingTranscripts.isDisjoint(with: copies.keys) else {
            throw SwitchError("רשומה ללא תמלול ורשומה עם תמלול מפנות לאותו נתיב יעד.")
        }
        let trust = try WorkspaceTrust.prepare(from: source.trustConfig, to: target.trustConfig)
        let pins = try PinTransfer.prepare(from: source.pinDatabase, to: target.pinDatabase,
                                           sessionIDs: sourceRecords.map(\.file.lastPathComponent)
                                               .filter { !keptRecords.contains($0) }.map { String($0.dropLast(".json".count)) },
                                           storage: storage, indexedDatabase: target.pinDatabase.map {
                                               $0.deletingLastPathComponent().deletingLastPathComponent()
                                                   .appendingPathComponent("IndexedDB/https_claude.ai_0.indexeddb.leveldb", isDirectory: true)
                                           }, replacedIDs: Set((sourceEntries + targetEntries).map(\.lastPathComponent)
                                               .filter { !keptRecords.contains($0) }.map { String($0.dropLast(".json".count)) }),
                                           run: pinHelper)
        defer { pins?.cleanUp() }
        for old in targetEntries where !keptRecords.contains(old.lastPathComponent) {
            guard let oldInfo = try? json(data(old)),
                  let url = transcriptURL(oldInfo, target.projects),
                  !incomingTranscripts.contains(url.path), !protected.contains(url) else { continue }
            if files.fileExists(atPath: url.path) { retireFiles.insert(url) }
            let companions = url.deletingPathExtension()
            retireFiles.formUnion(try sidecars(companions, into: companions).map { $0.1 })
        }
        if protected.union(keptTranscripts).contains(where: { url in
            let folder = url.deletingPathExtension().path + "/"
            return copies.keys.contains { $0.path == url.path || $0.path.hasPrefix(folder) }
                || retireFiles.contains { $0.path == url.path || $0.path.hasPrefix(folder) }
        }) {
            throw SwitchError("קובץ ביעד שייך גם לסביבת עבודה אחרת. ההעברה נעצרה לפני שינוי הרשימה.")
        }
        try checkTransfer()
        let backup = storage.appendingPathComponent("Backups").appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: backup, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var retainBackup = false
        defer { if !retainBackup { try? files.removeItem(at: backup) } }
        // Directory enumeration and constructed URLs can encode the same local path differently.
        let incomingCopyPaths = Set(copies.keys.map(\.path))
        retireFiles = retireFiles.filter { !incomingCopyPaths.contains($0.path) }
        var copyEvidence = HistoryCopyEvidence(source: source.records, target: target.records, storage: storage)
        copies = copies.filter { !copyEvidence.reuse(from: $0.value, to: $0.key) }
        let targetEntrySet = Set(targetEntries)
        changes = try changes.filter {
            try !existingNames.contains($0.record.lastPathComponent) || data($0.record) != $0.metadata
        }
        let changedRecords = Set(changes.map(\.record))
        let unchangedRecords = targetEntrySet.subtracting(changedRecords)
        let fullListBackup = unchangedRecords.count >= 64
            && snapshotDirectory(target.records, to: backup.appendingPathComponent("Conversation Records", isDirectory: true))
        let previousRecords = fullListBackup ? targetEntrySet.subtracting(unchangedRecords) : targetEntrySet
        var previousFiles = previousRecords.union(copies.keys.filter { files.fileExists(atPath: $0.path) }).union(retireFiles)
        previousFiles.formUnion(changes.map(\.record).filter {
            $0.deletingLastPathComponent().path != target.records.path || $0.lastPathComponent == archiveIndex.lastPathComponent
        }.filter { files.fileExists(atPath: $0.path) })
        var affected = Set(changes.map(\.record)).union(copies.keys).union(retireFiles)
        if let trust {
            try trust.validate()
            affected.insert(trust.file)
            if trust.previous != nil { previousFiles.insert(trust.file) }
        }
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
        result.backup = backup

        let trustDigest = trust.map { Data(SHA256.hash(data: $0.contents)) }
        let journal = ReplacementJournal(backup: backup, files: sortedPaths(affected).map {
            ReplacementJournal.File(destination: $0, savedName: savedNames[$0],
                                    writtenDigest: $0 == trust?.file ? trustDigest : nil, savedVersion: savedVersions[$0],
                                    preserveAttribution: $0 == preferences?.record ? true : nil,
                                    insertedWorktrees: $0 == worktrees?.change.record ? worktrees?.inserted : nil)
        }, createdFolders: workspaceFolders.filter { !files.fileExists(atPath: $0.path) })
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
            for folder in workspaceFolders { try files.createDirectory(at: folder, withIntermediateDirectories: true) }
            try checkTransfer()
            report(.copying, 0, copies.count)
            var createdParents: Set<URL> = []
            for (index, pair) in copies.enumerated() {
                try checkTransferPeriodically()
                let (destination, source) = pair
                let parent = destination.deletingLastPathComponent()
                if createdParents.insert(parent).inserted {
                    try files.createDirectory(at: parent, withIntermediateDirectories: true)
                }
                let sourceBefore = HistoryCopyEvidence.Stamp(source)
                try copyFile(from: source, to: destination, toNewPath: !previousFiles.contains(destination))
                mutated.insert(destination)
                copyEvidence.recordCopy(from: source, to: destination, sourceBefore: sourceBefore)
                report(.copying, index + 1, copies.count)
            }
            try checkTransfer()
            report(.updatingRecords, 0, changes.count)
            for (index, change) in changes.enumerated() {
                try checkTransferPeriodically()
                if try !existingNames.contains(change.record.lastPathComponent) || data(change.record) != change.metadata {
                    if change.record.deletingLastPathComponent().path != target.records.path {
                        try files.createDirectory(at: change.record.deletingLastPathComponent(), withIntermediateDirectories: true)
                    }
                    try change.metadata.write(to: change.record, options: .atomic)
                    mutated.insert(change.record)
                }
                report(.updatingRecords, index + 1, changes.count)
            }
            try checkTransfer()
            let removals = Array(retireFiles)
            report(.removing, 0, removals.count)
            for (index, file) in removals.enumerated() {
                try checkTransferPeriodically()
                try files.removeItem(at: file)
                mutated.insert(file)
                report(.removing, index + 1, removals.count)
            }
            if let trust {
                try checkTransfer()
                try trust.write()
                mutated.insert(trust.file)
                result.trustedWorkspaces = trust.count
                try checkTransfer()
            }
            if let pins {
                try checkTransfer()
                try pins.write { mutated.insert($0) }
                result.restoredPins = pins.count
                try checkTransfer()
            }
            try checkTransfer()
            try copyEvidence.validateReusedFiles()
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
        copyEvidence.save()
        result.updated = sourceRecords.count - keptRecords.intersection(sourceNames).count
        result.kept = keptMetadata.count
        return result
    }

    private static func sortedPaths(_ urls: Set<URL>) -> [URL] {
        urls.map { (url: $0, path: $0.path) }.sorted { $0.path < $1.path }.map(\.url)
    }

    private static func transcriptURL(_ metadata: [String: Any], _ projects: URL) -> URL? {
        guard let id = metadata["cliSessionId"] as? String, UUID(uuidString: id) != nil,
              let cwd = metadata["cwd"] as? String, cwd.hasPrefix("/") else { return nil }
        return projects.appendingPathComponent(slug(cwd), isDirectory: true).appendingPathComponent(id + ".jsonl")
    }

    private static func transcriptsInOtherOrganizations(_ location: Location) throws -> Set<URL> {
        let account = location.records.deletingLastPathComponent()
        let root = account.deletingLastPathComponent()
        guard root.lastPathComponent == "claude-code-sessions" else { return [] }
        var protected: Set<URL> = []
        for account in try list(root) where UUID(uuidString: account.lastPathComponent) != nil && isDirectory(account) {
            for org in try list(account) where UUID(uuidString: org.lastPathComponent) != nil &&
                org.path != location.records.path && isDirectory(org) {
                for file in try entries(org) {
                    if let transcript = transcriptURL(try json(data(file)), location.projects) { protected.insert(transcript) }
                }
            }
        }
        return protected
    }
}
