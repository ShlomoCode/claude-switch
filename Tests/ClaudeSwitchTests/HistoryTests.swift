import Foundation
import XCTest
@testable import ClaudeSwitch

final class HistoryTests: XCTestCase {
    func testSideNotesFollowSessionsWithoutReplacingTargetFiles() throws {
        try fixture { root, source, target in
            try write(["sessionId": "local_parent"], in: source)
            func profile(_ location: History.Location) -> History.Location {
                History.Location(records: location.records, pinDatabase: location.records.deletingLastPathComponent()
                    .appendingPathComponent("Local Storage/leveldb"))
            }
            let a = source.records.deletingLastPathComponent().appendingPathComponent("side-session-notes")
            let b = target.records.deletingLastPathComponent().appendingPathComponent("side-session-notes")
            for path in [a.appendingPathComponent("local_parent"), a.appendingPathComponent("local_other"),
                         b.appendingPathComponent("local_parent")] {
                try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
                try Data("keep".utf8).write(to: path.appendingPathComponent("existing"))
            }
            try Data("old".utf8).write(to: a.appendingPathComponent("local_parent/existing"))
            try Data("new".utf8).write(to: a.appendingPathComponent("local_parent/note"))
            _ = try History.replace(from: profile(source), to: profile(target), storage: root, requireClosed: {})
            XCTAssertEqual(try History.data(b.appendingPathComponent("local_parent/note")), Data("new".utf8))
            XCTAssertEqual(try History.data(b.appendingPathComponent("local_parent/existing")), Data("keep".utf8))
            XCTAssertFalse(FileManager.default.fileExists(atPath: b.appendingPathComponent("local_other").path))
        }
    }

    func testTransferKeepsNewerAndTargetOnlyRecordsAndDerivesTheArchiveIndex() throws {
        try fixture { root, source, target in
            try write(["sessionId": "local_moved", "lastActivityAt": 200, "isArchived": true,
                       "bridgeSessionIds": ["bridge"], "error": "failed"], in: source)
            try write(["sessionId": "local_shared", "lastActivityAt": 100, "title": "source"], in: source)
            let newer = try write(["sessionId": "local_shared", "lastActivityAt": 300, "isArchived": true, "title": "target"], in: target)
            let only = try write(["sessionId": "local_target", "lastActivityAt": 50], in: target)
            let before = try [newer, only].map { try History.data($0) }

            let result = try History.replace(from: source, to: target, storage: root, requireClosed: {})

            XCTAssertEqual(result.updated, 1)
            XCTAssertEqual(result.kept, 2)
            XCTAssertEqual(try [newer, only].map { try History.data($0) }, before)
            let moved = try History.json(History.data(target.records.appendingPathComponent("local_moved.json")))
            XCTAssertEqual(moved["bridgeSessionIds"] as? [String], [])
            XCTAssertNil(moved["error"])
            let index = try History.json(History.data(target.records.appendingPathComponent("archived-sessions.idx")))
            XCTAssertEqual(index["archived"] as? [String], ["local_moved", "local_shared"])
        }
    }

    func testRepeatedReplacementBacksUpTheRecordWithoutRewritingIt() throws {
        try fixture { root, source, target in
            try write(["sessionId": "local_shared", "lastActivityAt": 1], in: source)
            _ = try History.replace(from: source, to: target, storage: root, requireClosed: {})
            let file = target.records.appendingPathComponent("local_shared.json")
            let identifier = try file.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
            XCTAssertNotNil(identifier)

            let result = try History.replace(from: source, to: target, storage: root, requireClosed: {})
            let refreshed = URL(fileURLWithPath: file.path)
            let currentIdentifier = try refreshed.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
            XCTAssertEqual(identifier as? NSObject, currentIdentifier as? NSObject)
            XCTAssertEqual(result.updated, 1)
        }
    }

    func testOpenClaudeBlocksBeforeWriting() throws {
        try fixture { root, source, target in
            try write(["sessionId": "local_new"], in: source)
            XCTAssertThrowsError(try History.replace(from: source, to: target, storage: root) {
                throw SwitchError("Claude open")
            })
            XCTAssertTrue(try History.entries(target.records).isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Backups").path))
        }
    }

    // The closure counts requireClosed checks: the fourth runs after every record is written.
    func testFailureAfterRecordWritesRestoresTheTarget() throws {
        try fixture { root, source, target in
            try write(["sessionId": "local_shared", "lastActivityAt": 2], in: source)
            try write(["sessionId": "local_new"], in: source)
            let old = try write(["sessionId": "local_shared", "lastActivityAt": 1], in: target)
            let new = target.records.appendingPathComponent("local_new.json")
            let original = try History.data(old)
            var check = 0

            XCTAssertThrowsError(try History.replace(from: source, to: target, storage: root) {
                check += 1
                if check == 4 {
                    XCTAssertTrue(FileManager.default.fileExists(atPath: new.path))
                    throw SwitchError("interrupted")
                }
            }) { error in
                XCTAssertEqual((error as? History.ReplacementFailure)?.destinationRestored, true)
            }
            XCTAssertEqual(try History.data(old), original)
            XCTAssertFalse(FileManager.default.fileExists(atPath: new.path))
            XCTAssertFalse(History.hasPendingReplacement(storage: root))
        }
    }

    func testPendingReplacementAfterClaudeReopensRecoversOnNextClosedRun() throws {
        try fixture { root, source, target in
            try write(["sessionId": "local_shared", "lastActivityAt": 2], in: source)
            let old = try write(["sessionId": "local_shared", "lastActivityAt": 1], in: target)
            let original = try History.data(old)
            var check = 0
            XCTAssertThrowsError(try History.replace(from: source, to: target, storage: root) {
                check += 1
                if check >= 4 { throw SwitchError("Claude reopened") }
            }) { error in
                XCTAssertEqual((error as? History.ReplacementFailure)?.destinationRestored, false)
            }
            XCTAssertTrue(History.hasPendingReplacement(storage: root))
            XCTAssertNotEqual(try History.data(old), original)
            XCTAssertThrowsError(try History.recoverPending(storage: root) { throw SwitchError("Claude reopened") })
            XCTAssertNotNil(try History.recoverPending(storage: root, requireClosed: {}))
            XCTAssertEqual(try History.data(old), original)
            XCTAssertNil(try History.recoverPending(storage: root, requireClosed: {}))
        }
    }

    func testCompletedBackupDropsNewRecordAndArchiveIndex() throws {
        try fixture { root, source, target in
            try write(["sessionId": "local_new", "isArchived": true], in: source)
            let existing = try write(["sessionId": "local_old"], in: target)
            let previous = try History.data(existing)

            let result = try History.replace(from: source, to: target, storage: root, requireClosed: {})
            let index = target.records.appendingPathComponent("archived-sessions.idx")
            XCTAssertEqual(try History.json(History.data(index))["archived"] as? [String], ["local_new"])

            try History.restoreCompletedBackup(XCTUnwrap(result.backup), storage: root, requireClosed: {})
            XCTAssertEqual(try History.data(existing), previous)
            XCTAssertEqual(try History.entries(target.records).map(\.lastPathComponent), ["local_old.json"])
            XCTAssertFalse(FileManager.default.fileExists(atPath: index.path))
        }
    }

    func testTransferPreservesTheWorktreeLeaseForAnExistingCheckout() throws {
        try fixture { root, source, target in
            let branch = "session"
            let repo = root.appendingPathComponent("repo")
            let worktree = root.appendingPathComponent("checkout")
            try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
            func git(_ args: [String]) throws {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
                process.arguments = ["-C", repo.path] + args
                process.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                try process.run()
                process.waitUntilExit()
                XCTAssertEqual(process.terminationStatus, 0)
            }
            try git(["init", "-q", "-b", "main"])
            try git(["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                     "commit", "-q", "--allow-empty", "-m", "fixture"])
            try git(["worktree", "add", "-q", "-b", branch, worktree.path])
            let id = "local_" + UUID().uuidString.lowercased()
            let session = try write(["sessionId": id, "cwd": worktree.path], in: source)
            var info = try History.json(History.data(session))
            info["branch"] = branch
            info["originCwd"] = repo.path
            info["worktreeName"] = worktree.lastPathComponent
            info["worktreePath"] = worktree.path
            try JSONSerialization.data(withJSONObject: info).write(to: session)
            let sourceRegistry = root.appendingPathComponent("source-worktrees.json")
            let targetRegistry = root.appendingPathComponent("target-worktrees.json")
            let oldLease: [String: Any] = ["name": worktree.lastPathComponent, "path": worktree.path,
                "leasedBy": id, "baseRepo": repo.path, "branch": branch, "creationGrant": true]
            let other: [String: Any] = ["leasedBy": "other"]
            var pooled = oldLease
            pooled["leasedBy"] = NSNull()
            let original = try JSONSerialization.data(withJSONObject: ["schemaVersion": 2,
                "worktrees": ["other": other, worktree.lastPathComponent: pooled]])
            try JSONSerialization.data(withJSONObject: ["schemaVersion": 2, "worktrees": [worktree.lastPathComponent: oldLease]])
                .write(to: sourceRegistry)
            try original.write(to: targetRegistry)
            let from = History.Location(records: source.records, worktreeRegistry: sourceRegistry)
            let to = History.Location(records: target.records, worktreeRegistry: targetRegistry)

            let result = try History.replace(from: from, to: to, storage: root, requireClosed: {})
            var registry = try History.json(History.data(targetRegistry))
            var leases = try XCTUnwrap(registry["worktrees"] as? [String: [String: Any]])
            XCTAssertEqual(leases[worktree.lastPathComponent]?["leasedBy"] as? String, id)
            XCTAssertEqual(leases[worktree.lastPathComponent]?["adopted"] as? Bool, true)
            XCTAssertEqual(leases["other"]?["leasedBy"] as? String, "other")
            XCTAssertNil(leases[worktree.lastPathComponent]?["creationGrant"])
            leases["other"]?["note"] = "updated by Desktop after transfer"
            registry["worktrees"] = leases
            try JSONSerialization.data(withJSONObject: registry).write(to: targetRegistry, options: .atomic)
            try History.restoreCompletedBackup(XCTUnwrap(result.backup), storage: root, requireClosed: {})
            let restored = try XCTUnwrap(History.json(History.data(targetRegistry))["worktrees"] as? [String: [String: Any]])
            XCTAssertTrue(restored[worktree.lastPathComponent]?["leasedBy"] is NSNull)
            XCTAssertEqual(restored["other"]?["note"] as? String, "updated by Desktop after transfer")
        }
    }

    func testConcurrentReplacementCannotAcquireHistoryLock() throws {
        try fixture { root, source, target in
            try write(["sessionId": "local_source"], in: source)
            try History.withReplacementLock(storage: root) {
                XCTAssertThrowsError(try History.replace(from: source, to: target, storage: root, requireClosed: {}))
            }
            XCTAssertTrue(try History.entries(target.records).isEmpty)
            XCTAssertFalse(History.hasPendingReplacement(storage: root))
        }
    }

    func testProfileConfigurationBecomesAvailableDuringLookup() throws {
        try fixture { root, _, _ in
            let account = UUID().uuidString
            let org = UUID().uuidString
            let records = root.appendingPathComponent("claude-code-sessions/\(account)/\(org)")
            try FileManager.default.createDirectory(at: records, withIntermediateDirectories: true)
            let config = root.appendingPathComponent("config.json")
            let bytes = try JSONSerialization.data(withJSONObject: ["lastKnownAccountUuid": account])
            let written = expectation(description: "config published")
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(30)) {
                defer { written.fulfill() }
                do { try bytes.write(to: config, options: .atomic) }
                catch { XCTFail(error.localizedDescription) }
            }
            XCTAssertEqual(try History.location(desktop: root, displayName: "test").records.lastPathComponent, org)
            wait(for: [written], timeout: 2)
        }
    }

    func testMissingCurrentOrganizationNeverFallsBackToAnotherOrganization() throws {
        try fixture { root, _, _ in
            let uuid = UUID().uuidString
            let active = UUID().uuidString
            let former = UUID().uuidString
            let account = root.appendingPathComponent("claude-code-sessions").appendingPathComponent(uuid)
            try FileManager.default.createDirectory(at: account.appendingPathComponent(former), withIntermediateDirectories: true)
            let config = root.appendingPathComponent("config.json")
            try JSONSerialization.data(withJSONObject: ["lastKnownAccountUuid": uuid, "lastKnownOrgUuid": active])
                .write(to: config)

            XCTAssertThrowsError(try History.location(desktop: root, displayName: "test"))
            try FileManager.default.createDirectory(at: account.appendingPathComponent(active), withIntermediateDirectories: true)
            XCTAssertEqual(try History.location(desktop: root, displayName: "test").records.lastPathComponent, active)
        }
    }

    func testAliasedSourceAndDestinationAreRejectedBeforeWriting() throws {
        try fixture { root, source, _ in
            try write(["sessionId": "local_original"], in: source)
            let alias = root.appendingPathComponent("alias")
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: source.records)
            XCTAssertThrowsError(try History.replace(from: source, to: History.Location(records: alias), storage: root, requireClosed: {}))
            XCTAssertFalse(History.hasPendingReplacement(storage: root))
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Backups").path))
        }
    }

    private func fixture(_ test: (URL, History.Location, History.Location) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func location(_ name: String) throws -> History.Location {
            let records = root.appendingPathComponent(name).appendingPathComponent("records")
            try FileManager.default.createDirectory(at: records, withIntermediateDirectories: true)
            return .init(records: records)
        }
        try test(root, location("source"), location("target"))
    }

    @discardableResult
    private func write(_ record: [String: Any], in location: History.Location) throws -> URL {
        let file = location.records.appendingPathComponent((record["sessionId"] as! String) + ".json")
        try JSONSerialization.data(withJSONObject: record).write(to: file)
        return file
    }
}
