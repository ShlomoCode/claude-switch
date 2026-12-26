import CryptoKit
import Foundation

enum PinTransfer {
    struct Report: Decodable {
        let restored: Int
        let changed: Bool
    }

    typealias Helper = (_ source: URL, _ target: URL, _ eligible: URL) throws -> Report
    struct Update {
        let target: URL
        let scratch: URL
        let count: Int
        let copies: [URL: URL]
        let removals: Set<URL>
        private let before: [URL: [String: Data]]

        fileprivate init(target: URL, scratch: URL, count: Int, copies: [URL: URL],
                         removals: Set<URL>, before: [URL: [String: Data]]) {
            self.target = target
            self.scratch = scratch
            self.count = count
            self.copies = copies
            self.removals = removals
            self.before = before
        }

        var affected: Set<URL> { Set(copies.keys).union(removals) }

        var previousFiles: Set<URL> {
            affected.filter { file in
                before.contains { directory, identifiers in
                    directory.path == file.deletingLastPathComponent().path && identifiers[file.lastPathComponent] != nil
                }
            }
        }

        func validate() throws {
            for (directory, original) in before {
                guard try PinTransfer.snapshot(directory) == original else {
                    throw SwitchError("נתוני הנעיצות ביעד השתנו בזמן המעבר.")
                }
            }
        }

        func write(recordMutation: (URL) -> Void) throws {
            try validate()
            for directory in before.keys {
                try History.files.createDirectory(at: directory, withIntermediateDirectories: true,
                                                   attributes: [.posixPermissions: 0o700])
            }
            // CURRENT points at the manifest, which in turn refers to the data files.
            let ordered = copies.keys.sorted {
                let a = $0.lastPathComponent
                let b = $1.lastPathComponent
                if a == "CURRENT" { return false }
                if b == "CURRENT" { return true }
                return a < b
            }
            for destination in ordered {
                guard let staged = copies[destination] else { continue }
                try History.copyFile(from: staged, to: destination)
                recordMutation(destination)
            }
            for file in removals.sorted(by: { $0.path < $1.path }) {
                try History.files.removeItem(at: file)
                recordMutation(file)
            }
        }

        func cleanUp() {
            try? History.files.removeItem(at: scratch)
        }
    }

    static func prepare(from source: URL?, to target: URL?, sessionIDs: [String],
                        storage: URL, indexedDatabase: URL? = nil, replacedIDs: Set<String>? = nil,
                        run: Helper = runHelper) throws -> Update? {
        guard let source, let target, !sessionIDs.isEmpty,
              try databaseFiles(source).contains(where: { $0.lastPathComponent == "CURRENT" }) else { return nil }
        guard source.resolvingSymlinksInPath().standardizedFileURL.path
                != target.resolvingSymlinksInPath().standardizedFileURL.path else {
            throw SwitchError("מסדי הנעיצות של המקור והיעד צריכים להיות נפרדים.")
        }

        let scratch = storage.appendingPathComponent(".pin-transfer-" + UUID().uuidString)
        try History.files.createDirectory(at: scratch, withIntermediateDirectories: true,
                                           attributes: [.posixPermissions: 0o700])
        var keepScratch = false
        defer {
            if !keepScratch { try? History.files.removeItem(at: scratch) }
        }

        let sourceCopy = scratch.appendingPathComponent("source")
        let targetCopy = scratch.appendingPathComponent("target")
        try copyDatabase(source, to: sourceCopy)
        var stores = [(target, targetCopy)]
        if let indexedDatabase, try databaseFiles(indexedDatabase).contains(where: { $0.lastPathComponent == "CURRENT" }) {
            stores.append((indexedDatabase, scratch.appendingPathComponent("indexeddb", isDirectory: true)))
        }
        var before: [URL: [String: Data]] = [:]
        for (live, staged) in stores {
            try copyDatabase(live, to: staged)
            let original = try snapshot(staged)
            guard original == (try snapshot(live)) else {
                throw SwitchError("נתוני הנעיצות ביעד השתנו בזמן המעבר.")
            }
            before[live] = original
        }
        let eligible = scratch.appendingPathComponent("sessions.json")
        try JSONEncoder().encode(sessionIDs).write(to: eligible, options: .atomic)
        if let replacedIDs {
            try JSONEncoder().encode(replacedIDs.sorted()).write(to: scratch.appendingPathComponent("replaced.json"), options: .atomic)
        }
        let report = try run(sourceCopy, targetCopy, eligible)
        let count = report.restored
        guard count >= 0 else { throw SwitchError("מספר הנעיצות שהתקבל אינו תקין.") }
        guard report.changed else { return nil }

        var copies: [URL: URL] = [:]
        var removals: Set<URL> = []
        for (live, staged) in stores {
            let after = try snapshot(staged)
            let original = before[live] ?? [:]
            for (name, digest) in after where original[name] != digest {
                copies[live.appendingPathComponent(name)] = staged.appendingPathComponent(name)
            }
            removals.formUnion(original.keys.filter { after[$0] == nil }.map { live.appendingPathComponent($0) })
        }
        guard !copies.isEmpty || !removals.isEmpty else {
            throw SwitchError("עדכון רשימת הנעיצות לא הושלם.")
        }
        let update = Update(target: target, scratch: scratch, count: count, copies: copies,
                            removals: removals, before: before)
        keepScratch = true
        return update
    }

    private static func copyDatabase(_ source: URL, to target: URL) throws {
        let files = try databaseFiles(source)
        try History.files.createDirectory(at: target, withIntermediateDirectories: true,
                                           attributes: [.posixPermissions: 0o700])
        for file in files {
            try History.copyFile(from: file, to: target.appendingPathComponent(file.lastPathComponent))
        }
    }

    private static func snapshot(_ directory: URL) throws -> [String: Data] {
        try Dictionary(uniqueKeysWithValues: databaseFiles(directory).map { file in
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            var digest = SHA256()
            while let bytes = try handle.read(upToCount: 1_048_576), !bytes.isEmpty {
                digest.update(data: bytes)
            }
            return (file.lastPathComponent, Data(digest.finalize()))
        })
    }

    private static func databaseFiles(_ directory: URL) throws -> [URL] {
        let entries: [URL]
        do {
            entries = try History.files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain
            && error.code == NSFileReadNoSuchFileError {
            return []
        }
        guard History.isDirectory(directory) else {
            throw SwitchError("תיקיית הנעיצות אינה תיקייה מקומית רגילה.")
        }
        let relevant = entries.filter {
            $0.lastPathComponent.range(of: #"^(CURRENT(\.bak)?|MANIFEST-[0-9]+|[0-9]+\.(ldb|sst|log))$"#,
                                       options: .regularExpression) != nil
        }
        for file in relevant { try History.validateFile(file) }
        return relevant
    }

    static func runHelper(_ source: URL, _ target: URL, _ eligible: URL) throws -> Report {
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/PinStore")
        let process = Process()
        let output = Pipe()
        process.executableURL = helper
        process.arguments = ["-from", source.path, "-to", target.path, "-ids", eligible.path]
        let indexed = target.deletingLastPathComponent().appendingPathComponent("indexeddb", isDirectory: true)
        if History.isDirectory(indexed) {
            process.arguments?.append(contentsOf: ["-indexed-db", indexed.path])
        }
        let replaced = target.deletingLastPathComponent().appendingPathComponent("replaced.json")
        if History.files.fileExists(atPath: replaced.path) {
            process.arguments?.append(contentsOf: ["-replaced-ids", replaced.path])
        }
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let response = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let report = try? JSONDecoder().decode(Report.self, from: response) else {
            throw SwitchError("קריאת או עדכון הנעיצות ושיחות הצד נכשלו לפני שינוי היעד.")
        }
        return report
    }
}
