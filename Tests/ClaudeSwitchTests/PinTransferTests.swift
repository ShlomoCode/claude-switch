import Foundation
import XCTest
@testable import ClaudeSwitch

final class PinTransferTests: XCTestCase {
    func testPreparationOnlyStagesAffectedDatabaseFilesAndKeepsDiagnostics() throws {
        try fixture { source, target, root in
            try write("old-manifest", "CURRENT", in: target)
            try write("target-previous-data", "000001.ldb", in: target)
            try write("keep this diagnostic", "LOG", in: target)
            try write("keep this lock", "LOCK", in: target)
            let ids = ["local_record"]

            let update = try XCTUnwrap(PinTransfer.prepare(from: source, to: target,
                                                        sessionIDs: ids, storage: root) { sourceCopy, staged, eligible in
                XCTAssertNotEqual(sourceCopy, source)
                XCTAssertNotEqual(staged, target)
                XCTAssertEqual(try JSONDecoder().decode([String].self, from: Data(contentsOf: eligible)), ids)
                XCTAssertFalse(FileManager.default.fileExists(atPath: staged.appendingPathComponent("LOCK").path))
                XCTAssertFalse(FileManager.default.fileExists(atPath: staged.appendingPathComponent("LOG").path))
                try write("new-manifest", "CURRENT", in: staged)
                try write("unchanged browser keys plus new pins", "000002.ldb", in: staged)
                try FileManager.default.removeItem(at: staged.appendingPathComponent("000001.ldb"))
                return .init(restored: 1, changed: true)
            })
            defer { update.cleanUp() }

            XCTAssertEqual(try read("CURRENT", in: target), "old-manifest")
            XCTAssertEqual(update.count, 1)
            XCTAssertEqual(Set(update.previousFiles.map(\.lastPathComponent)), ["CURRENT", "000001.ldb"])
            var written: Set<String> = []
            try update.write { written.insert($0.lastPathComponent) }
            XCTAssertEqual(written, ["CURRENT", "000001.ldb", "000002.ldb"])
            XCTAssertEqual(try read("CURRENT", in: target), "new-manifest")
            XCTAssertEqual(try read("LOG", in: target), "keep this diagnostic")
            XCTAssertEqual(try read("LOCK", in: target), "keep this lock")
        }
    }

    func testDestinationChangesBlockStagedPinWrite() throws {
        try fixture { source, target, root in
            try write("old-manifest", "CURRENT", in: target)
            let update = try XCTUnwrap(PinTransfer.prepare(from: source, to: target,
                                                        sessionIDs: ["local_record"], storage: root) { _, staged, _ in
                try write("new-manifest", "CURRENT", in: staged)
                return .init(restored: 1, changed: true)
            })
            defer { update.cleanUp() }

            try write("external-change", "CURRENT", in: target)
            XCTAssertThrowsError(try update.write { _ in XCTFail("Stale update was applied") })
            XCTAssertEqual(try read("CURRENT", in: target), "external-change")
        }
    }

    func testNoPinsDoesNotTransferDatabaseChanges() throws {
        try fixture { source, target, root in
            try write("old-manifest", "CURRENT", in: target)
            let update = try PinTransfer.prepare(from: source, to: target,
                                                sessionIDs: ["local_record"], storage: root) { _, staged, _ in
                try write("irrelevant-manifest", "CURRENT", in: staged)
                return .init(restored: 0, changed: false)
            }

            XCTAssertNil(update)
            XCTAssertEqual(try read("CURRENT", in: target), "old-manifest")
            XCTAssertEqual(try Set(FileManager.default.contentsOfDirectory(atPath: root.path)), ["source", "target"])
        }
    }

    func testHistoryRollbackRestoresPinsAndConversationListTogether() throws {
        try fixture { source, target, root in
            let sourceRecords = root.appendingPathComponent("source-records")
            let targetRecords = root.appendingPathComponent("target-records")
            for directory in [sourceRecords, targetRecords] {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            let new = "local_from_source"
            let previous = "local_previous"
            try write("{\"sessionId\":\"\(new)\",\"cwd\":\"/tmp\"}", new + ".json", in: sourceRecords)
            try write("{\"sessionId\":\"\(previous)\"}", previous + ".json", in: targetRecords)
            try write("old-manifest", "CURRENT", in: target)

            XCTAssertThrowsError(try History.replace(
                from: .init(records: sourceRecords, projects: root.appendingPathComponent("source-projects"), pinDatabase: source),
                to: .init(records: targetRecords, projects: root.appendingPathComponent("target-projects"), pinDatabase: target),
                storage: root,
                validate: {
                    if try read("CURRENT", in: target) == "new-manifest" {
                        throw SwitchError("Stop after pins are written")
                    }
                },
                pinHelper: { _, staged, eligible in
                    XCTAssertEqual(try JSONDecoder().decode([String].self, from: Data(contentsOf: eligible)), [new])
                    try write("new-manifest", "CURRENT", in: staged)
                    return .init(restored: 1, changed: true)
                },
                requireClosed: {}
            )) { error in
                XCTAssertEqual((error as? History.ReplacementFailure)?.destinationRestored, true)
            }

            XCTAssertEqual(try read("CURRENT", in: target), "old-manifest")
            XCTAssertEqual(try History.entries(targetRecords).map(\.lastPathComponent), [previous + ".json"])
            XCTAssertFalse(History.hasPendingReplacement(storage: root))
        }
    }

    private func fixture(_ run: (_ source: URL, _ target: URL, _ root: URL) throws -> Void) throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("source")
        let target = root.appendingPathComponent("target")
        defer { try? files.removeItem(at: root) }
        for directory in [source, target] { try files.createDirectory(at: directory, withIntermediateDirectories: true) }
        try write("source-manifest", "CURRENT", in: source)
        try run(source, target, root)
    }

    private func write(_ contents: String, _ file: String, in directory: URL) throws {
        try Data(contents.utf8).write(to: directory.appendingPathComponent(file))
    }

    private func read(_ file: String, in directory: URL) throws -> String {
        try String(contentsOf: directory.appendingPathComponent(file), encoding: .utf8)
    }
}
