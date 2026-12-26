import Foundation

extension History {
    static func missingNotes(from source: Location, to target: Location, sessions: Set<String>) throws -> [URL: URL] {
        guard let input = source.pinDatabase, let output = target.pinDatabase else { return [:] }
        func notes(_ database: URL) -> URL {
            database.deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("side-session-notes", isDirectory: true)
        }
        let sourceRoot = notes(input)
        let targetRoot = notes(output)
        guard isDirectory(sourceRoot) else { return [:] }
        var missing: [URL: URL] = [:]
        func collect(_ directory: URL, _ destination: URL) throws {
            if (try? destination.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                throw SwitchError("תיקיית הערות שיחות הצד ביעד היא קישור.")
            }
            if files.fileExists(atPath: destination.path), !isDirectory(destination) {
                throw SwitchError("נתיב הערות שיחות הצד ביעד אינו תיקייה.")
            }
            for item in try list(directory) {
                let name = item.lastPathComponent
                if directory == sourceRoot && (!sessions.contains(name) || !isDirectory(item)) { continue }
                let next = destination.appendingPathComponent(name)
                if isDirectory(item) {
                    try collect(item, next)
                } else if !files.fileExists(atPath: next.path) {
                    try validateFile(item)
                    missing[next] = item
                }
            }
        }
        try collect(sourceRoot, targetRoot)
        return missing
    }
}
