import CryptoKit
import Darwin
import Foundation

struct HistoryCopyEvidence {
    struct Stamp: Codable, Hashable {
        private let fields: [Int64]

        init?(_ file: URL) {
            var info = stat()
            guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
            // A write or atomic replace invalidates the proof even if the modification date is restored.
            fields = [Int64(info.st_dev), Int64(bitPattern: info.st_ino), Int64(info.st_gen), info.st_size,
                      Int64(info.st_ctimespec.tv_sec), Int64(info.st_ctimespec.tv_nsec),
                      Int64(info.st_mtimespec.tv_sec), Int64(info.st_mtimespec.tv_nsec)]
        }
    }

    private struct Entry: Codable, Hashable {
        let first: Stamp
        let second: Stamp
    }

    private let file: URL
    private let old: Set<Entry>
    private var current: Set<Entry> = []
    private var reused: [(source: URL, target: URL, version: Entry)] = []

    init(source: URL, target: URL, storage: URL) {
        let pair = [source, target].map { $0.resolvingSymlinksInPath().standardizedFileURL.path }
            .sorted().joined(separator: "\0")
        let key = SHA256.hash(data: Data(pair.utf8)).map { String(format: "%02x", $0) }.joined()
        file = storage.appendingPathComponent("Copy Evidence", isDirectory: true).appendingPathComponent(key + ".json")
        old = (try? JSONDecoder().decode(Set<Entry>.self, from: History.data(file))) ?? []
    }

    mutating func reuse(from source: URL, to target: URL) -> Bool {
        guard let output = Stamp(target), let input = Stamp(source) else { return false }
        let proof = Entry(first: input, second: output)
        let reverse = Entry(first: output, second: input)
        if old.contains(proof) {
            current.insert(proof)
            reused.append((source, target, proof))
            return true
        }
        if old.contains(reverse) {
            current.insert(reverse)
            reused.append((source, target, proof))
            return true
        }
        guard History.sameSmallFile(source, target), Stamp(source) == input, Stamp(target) == output else {
            return false
        }
        current.insert(proof)
        reused.append((source, target, proof))
        return true
    }

    func validateReusedFiles() throws {
        guard reused.allSatisfy({
            Stamp($0.source) == $0.version.first && Stamp($0.target) == $0.version.second
        }) else {
            throw SwitchError("קובץ שיחה השתנה במהלך המעבר. נסה שוב אחרי סיום העבודה עליו.")
        }
    }

    mutating func recordCopy(from source: URL, to target: URL, sourceBefore: Stamp?) {
        guard let sourceBefore, Stamp(source) == sourceBefore, let installed = Stamp(target) else { return }
        current.insert(Entry(first: sourceBefore, second: installed))
    }

    func save() {
        guard current != old else { return }
        let directory = file.deletingLastPathComponent()
        do {
            try History.files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(current).write(to: file, options: .atomic)
        } catch {
            // The data transfer is complete even when the optional copy evidence cannot be saved.
        }
    }
}
