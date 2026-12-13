import CryptoKit
import Darwin
import Foundation

extension History {
    struct ReplacementFailure: LocalizedError {
        let backup: URL
        let destinationRestored: Bool
        let reason: String

        var errorDescription: String? {
            let recovery = destinationRestored
                ? "היעד חזר למצבו הקודם."
                : "השחזור ממתין. סגור את ‪Claude‬ כדי להשלים אותו לפני המעבר הבא."
            return "ההחלפה נעצרה. \(reason)\n\(recovery)\nגיבוי: ‪\(backup.path)‬"
        }
    }

    struct ReplacementJournal: Codable {
        struct File: Codable {
            let destination: URL
            let savedName: String?
            let writtenDigest: Data?
            var savedVersion: FileVersion? = nil
            var preserveAttribution: Bool? = nil
            var insertedWorktrees: [String: Data]? = nil

            func destinationVersion() throws -> FileVersion? {
                // Desktop can update the registry just by opening the profile.
                if insertedWorktrees != nil { return nil }
                guard preserveAttribution == true else { return try History.fileVersion(destination) }
                guard History.files.fileExists(atPath: destination.path) else { return nil }
                try History.validateFile(destination)
                let settings = try CommitAttribution.settingsWithoutAttribution(History.data(destination))
                return FileVersion(length: settings.count, modified: nil, digest: Data(SHA256.hash(data: settings)))
            }
        }

        let backup: URL
        let files: [File]
        var createdFolders: Set<URL>? = nil

        func validateSnapshots(_ restoreFiles: [File]) throws {
            for file in restoreFiles {
                guard let name = file.savedName else { continue }
                guard !name.isEmpty, name.allSatisfy({ $0.isASCII && $0.isNumber }) else {
                    throw SwitchError("שם קובץ בגיבוי אינו תקין.")
                }
                let saved = backup.appendingPathComponent(name)
                try History.validateFile(saved)
                if let expected = file.savedVersion, try History.fileVersion(saved, digest: true) != expected {
                    throw SwitchError("קובץ בגיבוי השתנה. השחזור נעצר.")
                }
            }
        }

        func restore(only mutated: Set<URL>? = nil, requireClosed: () throws -> Void) throws {
            let restoreFiles = mutated.map { paths in files.filter { paths.contains($0.destination) } } ?? files
            try validateSnapshots(restoreFiles)
            for (index, file) in restoreFiles.reversed().enumerated() {
                if index.isMultiple(of: 32) { try requireClosed() }
                // CLI settings can be changed independently after an interrupted Desktop transfer.
                if let digest = file.writtenDigest {
                    guard History.files.fileExists(atPath: file.destination.path),
                          try Data(SHA256.hash(data: History.data(file.destination))) == digest else { continue }
                }
                if let inserted = file.insertedWorktrees {
                    let original = try file.savedName.map { try History.data(backup.appendingPathComponent($0)) }
                    try WorktreeRegistry.undoInsertions(inserted, at: file.destination, original: original)
                    continue
                }
                if file.preserveAttribution == true {
                    let saved = try file.savedName.map { try History.data(backup.appendingPathComponent($0)) }
                    let current = try file.destinationVersion().map { _ in try History.data(file.destination) }
                    if let restored = try CommitAttribution.restoringSettings(saved, preserving: current) {
                        try History.files.createDirectory(at: file.destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try restored.write(to: file.destination, options: .atomic)
                    } else if current != nil {
                        try History.files.removeItem(at: file.destination)
                    }
                    continue
                }
                if let savedName = file.savedName {
                    try History.files.createDirectory(at: file.destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try History.copyFile(from: backup.appendingPathComponent(savedName), to: file.destination)
                } else if History.files.fileExists(atPath: file.destination.path) {
                    try History.files.removeItem(at: file.destination)
                }
            }
            for folder in createdFolders ?? [] where History.isDirectory(folder) {
                try requireClosed()
                if try History.list(folder).isEmpty { try History.files.removeItem(at: folder) }
            }
        }
    }

    struct FileVersion: Codable, Equatable {
        let length: Int
        let modified: Date?
        let digest: Data?
    }

    static func fileVersion(_ url: URL, digest: Bool = false) throws -> FileVersion? {
        guard files.fileExists(atPath: url.path) else { return nil }
        try validateFile(url)
        let info = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let length = info.fileSize ?? -1
        // Verify small backups by content without reading multi-gigabyte cloned transcripts.
        let checksum = digest && length <= 1_048_576 ? try Data(SHA256.hash(data: data(url))) : nil
        return FileVersion(length: length, modified: checksum == nil ? info.contentModificationDate : nil, digest: checksum)
    }

    static func restoreCompletedBackup(_ backup: URL, storage: URL = ProfileStore.root,
                                       requireClosed: () throws -> Void) throws {
        try withReplacementLock(storage: storage) {
            try requireClosed()
            guard !hasPendingReplacement(storage: storage),
                  backup.deletingLastPathComponent().standardizedFileURL.path ==
                    storage.appendingPathComponent("Backups").standardizedFileURL.path else {
                throw SwitchError("יש להשלים את השחזור הממתין לפני ביטול המעבר.")
            }
            let journal = try JSONDecoder().decode(ReplacementJournal.self,
                from: data(backup.appendingPathComponent("Recovery.json")))
            let committed = try JSONDecoder().decode([FileVersion?].self,
                from: data(backup.appendingPathComponent("Completed.json")))
            guard journal.backup.path == backup.path,
                  try journal.files.map({ try $0.destinationVersion() }) == committed else {
                throw SwitchError("קבצי היעד השתנו מאז המעבר.")
            }
            try journal.validateSnapshots(journal.files)
            try savePending(journal, storage: storage)
            _ = try recoverLocked(storage: storage, requireClosed: requireClosed)
        }
    }

    static func pruneOldBackups(keeping count: Int, storage: URL = ProfileStore.root) throws -> Int {
        try withReplacementLock(storage: storage) {
            guard !hasPendingReplacement(storage: storage) else {
                throw SwitchError("יש להשלים את השחזור הממתין לפני ניקוי גיבויים.")
            }
            let directory = storage.appendingPathComponent("Backups", isDirectory: true)
            let backups = try list(directory).filter { UUID(uuidString: $0.lastPathComponent) != nil && isDirectory($0) }
                .map { url in
                    (url, try url.resourceValues(forKeys: [.creationDateKey]).creationDate ?? .distantPast)
                }
                .sorted { $0.1 > $1.1 }
            let removable = backups.dropFirst(count)
            for (backup, _) in removable { try files.removeItem(at: backup) }
            return removable.count
        }
    }

    private static func pendingURL(_ storage: URL) -> URL {
        storage.appendingPathComponent("PendingReplacement.json")
    }

    static func hasPendingReplacement(storage: URL = ProfileStore.root) -> Bool {
        files.fileExists(atPath: pendingURL(storage).path)
    }

    static func withReplacementLock<T>(storage: URL, _ run: () throws -> T) throws -> T {
        try files.createDirectory(at: storage, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lock = storage.appendingPathComponent("History.lock")
        let handle = Darwin.open(lock.path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard handle >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(handle) }
        guard flock(handle, LOCK_EX | LOCK_NB) == 0 else {
            throw SwitchError("העברת שיחות אחרת נמצאת בתהליך.")
        }
        return try run()
    }

    static func savePending(_ journal: ReplacementJournal, storage: URL) throws {
        try JSONEncoder().encode(journal).write(to: pendingURL(storage), options: .atomic)
    }

    static func clearPending(storage: URL) throws {
        try files.removeItem(at: pendingURL(storage))
    }

    static func recoverPending(storage: URL = ProfileStore.root, requireClosed: () throws -> Void) throws -> URL? {
        guard hasPendingReplacement(storage: storage) else { return nil }
        return try withReplacementLock(storage: storage) {
            try recoverLocked(storage: storage, requireClosed: requireClosed)
        }
    }

    static func recoverLocked(storage: URL, requireClosed: () throws -> Void) throws -> URL? {
        guard hasPendingReplacement(storage: storage) else { return nil }
        let journal = try JSONDecoder().decode(ReplacementJournal.self, from: data(pendingURL(storage)))
        do {
            try requireClosed()
            try journal.restore(requireClosed: requireClosed)
            try clearPending(storage: storage)
            return journal.backup
        } catch {
            throw ReplacementFailure(backup: journal.backup, destinationRestored: false, reason: error.localizedDescription)
        }
    }

    static func validateFile(_ url: URL) throws {
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard info.isRegularFile == true && info.isSymbolicLink != true else {
            throw SwitchError("נמצא קובץ שיחה שאינו קובץ רגיל.")
        }
    }

    static func sameSmallFile(_ source: URL, _ destination: URL) -> Bool {
        var targetInfo = stat()
        guard lstat(destination.path, &targetInfo) == 0, targetInfo.st_mode & S_IFMT == S_IFREG,
              (0...1_048_576).contains(targetInfo.st_size) else { return false }
        let input = Darwin.open(source.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard input >= 0 else { return false }
        defer { Darwin.close(input) }
        var sourceInfo = stat()
        guard fstat(input, &sourceInfo) == 0, sourceInfo.st_mode & S_IFMT == S_IFREG,
              targetInfo.st_size == sourceInfo.st_size else { return false }
        let output = Darwin.open(destination.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard output >= 0 else { return false }
        defer { Darwin.close(output) }
        var openedTarget = stat()
        guard fstat(output, &openedTarget) == 0, openedTarget.st_mode & S_IFMT == S_IFREG,
              openedTarget.st_size == sourceInfo.st_size else { return false }
        let size = Int(sourceInfo.st_size)
        return withUnsafeTemporaryAllocation(byteCount: max(1, size) * 2, alignment: 8) { buffers in
            let sourceBytes = buffers.baseAddress!
            let targetBytes = sourceBytes + max(1, size)
            return pread(input, sourceBytes, size, 0) == size && pread(output, targetBytes, size, 0) == size
                && memcmp(sourceBytes, targetBytes, size) == 0
        }
    }

    static func snapshotDirectory(_ source: URL, to destination: URL) -> Bool {
        guard isDirectory(source) else { return false }
        if clonefile(source.path, destination.path, UInt32(CLONE_NOFOLLOW)) == 0 { return true }
        // A failed recursive clone can leave a partial directory.
        try? files.removeItem(at: destination)
        return false
    }

    static func copyFile(from source: URL, to destination: URL, toNewPath: Bool = false) throws {
        try validateFile(source)
        if toNewPath, clonefile(source.path, destination.path, 0) == 0 { return }
        // Stage replacements and non-clone copies so an existing target is never exposed half-written.
        let staged = destination.deletingLastPathComponent().appendingPathComponent(".claude-switch-" + UUID().uuidString)
        defer { try? files.removeItem(at: staged) }
        if clonefile(source.path, staged.path, 0) != 0 {
            try files.copyItem(at: source, to: staged)
        }
        guard rename(staged.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
