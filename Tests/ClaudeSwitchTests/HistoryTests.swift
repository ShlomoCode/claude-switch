import Foundation
import XCTest
@testable import ClaudeSwitch

final class HistoryTests: XCTestCase {
    func testRepeatTransferKeepsIncomingFileHistoryAndRetiresOnlyStaleFiles() throws {
        try fixture { root, source, target in
            let files = FileManager.default
            let id = UUID().uuidString
            _ = try record(id, "local_session", root, "transcript", in: source)
            let from = source.projects.deletingLastPathComponent()
                .appendingPathComponent("file-history/" + id, isDirectory: true)
            let to = target.projects.deletingLastPathComponent()
                .appendingPathComponent("file-history/" + id, isDirectory: true)
            try files.createDirectory(at: from, withIntermediateDirectories: true)
            try Data("keep".utf8).write(to: from.appendingPathComponent("kept"))
            _ = try History.replace(from: source, to: target, storage: root, requireClosed: {})
            try Data("stale".utf8).write(to: to.appendingPathComponent("stale"))

            _ = try History.replace(from: source, to: target, storage: root, requireClosed: {})

            XCTAssertEqual(try files.contentsOfDirectory(atPath: to.path), ["kept"])
            XCTAssertEqual(try History.data(to.appendingPathComponent("kept")), Data("keep".utf8))
        }
    }

    func testCopyEvidenceIsReusedInBothDirectionsAndExpiresWhenAFileChanges() throws {
        try fixture { root, source, target in
            let files = FileManager.default
            let id = UUID().uuidString
            let original = String(repeating: "a", count: 1_100_000)
            let sourceFile = try record(id, "local_session", root, original, in: source)
            let targetFile = target.projects.appendingPathComponent(History.slug(root.path)).appendingPathComponent(id + ".jsonl")
            func inode(_ file: URL) throws -> UInt64? {
                try files.attributesOfItem(atPath: file.path)[.systemFileNumber] as? UInt64
            }
            _ = try History.replace(from: source, to: target, storage: root, requireClosed: {})
            let originalSourceInode = try XCTUnwrap(inode(sourceFile))
            _ = try History.replace(from: target, to: source, storage: root, requireClosed: {})
            XCTAssertEqual(try inode(sourceFile), originalSourceInode)

            let previousDate = try XCTUnwrap(targetFile.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
            let handle = try FileHandle(forWritingTo: targetFile)
            try handle.truncate(atOffset: 1_000_000)
            try handle.close()
            try files.setAttributes([.modificationDate: previousDate], ofItemAtPath: targetFile.path)
            _ = try History.replace(from: source, to: target, storage: root, requireClosed: {})
            XCTAssertEqual(try History.data(targetFile), Data(original.utf8))
        }
    }

    func testRepeatTransferKeepsIdenticalFilesAndBacksUpDifferentBytes() throws {
        try fixture { root, source, target in
            let files = FileManager.default
            let unchangedID = UUID().uuidString
            let editedID = UUID().uuidString
            _ = try record(unchangedID, "local_same", root, "same", in: source)
            _ = try record(editedID, "local_edit", root, "new!", in: source)
            let unchanged = try record(unchangedID, "local_same", root, "same", in: target)
            let edited = try record(editedID, "local_edit", root, "new", in: target)
            let previousInode = try files.attributesOfItem(atPath: unchanged.path)[.systemFileNumber] as? UInt64

            let result = try History.replace(from: source, to: target, storage: root, requireClosed: {})

            XCTAssertNotNil(previousInode)
            XCTAssertEqual(try files.attributesOfItem(atPath: unchanged.path)[.systemFileNumber] as? UInt64, previousInode)
            XCTAssertEqual(try String(contentsOf: edited, encoding: .utf8), "new!")
            try History.restoreCompletedBackup(XCTUnwrap(result.backup), storage: root, requireClosed: {})
            XCTAssertEqual(try String(contentsOf: edited, encoding: .utf8), "new")
        }
    }

    func testTransferStopsIfAnUnchangedFileIsEditedAfterPlanning() throws {
        try fixture { root, source, target in
            let id = UUID().uuidString
            _ = try record(id, "local_session", root, "same", in: source)
            let existing = try record(id, "local_session", root, "same", in: target)
            var wroteExternalChange = false

            XCTAssertThrowsError(try History.replace(from: source, to: target, storage: root, progress: { phase in
                if phase.phase == .copying, !wroteExternalChange {
                    wroteExternalChange = true
                    try? Data("modified".utf8).write(to: existing)
                }
            }, requireClosed: {})) { error in
                XCTAssertEqual((error as? History.ReplacementFailure)?.destinationRestored, true)
            }
            XCTAssertTrue(wroteExternalChange)
            XCTAssertEqual(try History.data(existing), Data("modified".utf8))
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
            _ = try record(UUID().uuidString, id, worktree, "transcript", in: source)
            let session = source.records.appendingPathComponent(id + ".json")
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
            let from = History.Location(records: source.records, projects: source.projects, worktreeRegistry: sourceRegistry)
            let to = History.Location(records: target.records, projects: target.projects, worktreeRegistry: targetRegistry)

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

    func testTransferLeavesSharedCommitAttributionToAccountOpening() throws {
        try fixture { root, source, target in
            _ = try record(UUID().uuidString, "local_new", root, "new", in: source)
            let sourceSettings = source.projects.deletingLastPathComponent().appendingPathComponent("settings.json")
            let targetSettings = target.projects.deletingLastPathComponent().appendingPathComponent("settings.json")
            let original = Data(#"{"attribution":{"commit":"Custom credit","pr":"Target PR credit"}}"#.utf8)
            try Data(#"{"attribution":{"commit":"","pr":"Source PR credit"}}"#.utf8).write(to: sourceSettings)
            try original.write(to: targetSettings)

            _ = try History.replace(from: source, to: target, storage: root, requireClosed: {})
            let settings = try History.json(History.data(targetSettings))
            XCTAssertEqual(settings["attribution"] as? [String: String],
                           ["commit": "Custom credit", "pr": "Target PR credit"])
        }
    }

    func testUndoKeepsAttributionChangedAfterTransfer() throws {
        try fixture { root, source, target in
            _ = try record(UUID().uuidString, "local_new", root, "new", in: source)
            _ = try record(UUID().uuidString, "local_old", root, "old", in: target)
            let sourceSettings = source.projects.deletingLastPathComponent().appendingPathComponent("settings.json")
            let targetSettings = target.projects.deletingLastPathComponent().appendingPathComponent("settings.json")
            try Data(#"{"theme":"light"}"#.utf8).write(to: sourceSettings)
            try Data(#"{"theme":"dark","attribution":{"commit":"previous"}}"#.utf8).write(to: targetSettings)
            let result = try History.replace(from: source, to: target, storage: root, requireClosed: {})
            try Data(#"{"theme":"light","attribution":{"commit":""}}"#.utf8).write(to: targetSettings)

            try History.restoreCompletedBackup(XCTUnwrap(result.backup), storage: root, requireClosed: {})
            let settings = try History.json(History.data(targetSettings))
            XCTAssertEqual(settings["theme"] as? String, "dark")
            XCTAssertEqual(settings["attribution"] as? [String: String], ["commit": ""])
            XCTAssertEqual(try History.entries(target.records).map(\.lastPathComponent), ["local_old.json"])
        }
    }

    func testCompletedBackupDropsNewRecordAndArchiveIndex() throws {
        try fixture { root, source, target in
            let newID = UUID().uuidString
            _ = try record(newID, "local_new", root, "new", in: source)
            let record = source.records.appendingPathComponent("local_new.json")
            var info = try History.json(History.data(record))
            info["isArchived"] = true
            try JSONSerialization.data(withJSONObject: info).write(to: record)
            let existing = try self.record(UUID().uuidString, "local_old", root, "previous", in: target)

            let result = try History.replace(from: source, to: target, storage: root, requireClosed: {})
            let index = target.records.appendingPathComponent("archived-sessions.idx")
            XCTAssertEqual(try History.json(History.data(index))["archived"] as? [String], ["local_new"])

            try History.restoreCompletedBackup(XCTUnwrap(result.backup), storage: root, requireClosed: {})
            XCTAssertEqual(try History.data(existing), Data("previous".utf8))
            XCTAssertEqual(try History.entries(target.records).map(\.lastPathComponent), ["local_old.json"])
            XCTAssertFalse(FileManager.default.fileExists(atPath: index.path))
        }
    }

    private func fixture(_ test: (URL, History.Location, History.Location) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func location(_ name: String) throws -> History.Location {
            let profile = root.appendingPathComponent(name)
            let records = profile.appendingPathComponent("records")
            let projects = profile.appendingPathComponent("projects")
            for folder in [records, projects] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            return .init(records: records, projects: projects)
        }
        try test(root, location("source"), location("target"))
    }

    private func record(_ id: String, _ name: String, _ cwd: URL, _ content: String, in location: History.Location) throws -> URL {
        let bytes = try JSONSerialization.data(withJSONObject: ["sessionId": name, "cliSessionId": id, "cwd": cwd.path])
        try bytes.write(to: location.records.appendingPathComponent(name + ".json"))
        let folder = location.projects.appendingPathComponent(History.slug(cwd.path))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let transcript = folder.appendingPathComponent(id + ".jsonl")
        try Data(content.utf8).write(to: transcript)
        return transcript
    }

    func testReplaceBacksUpOverwrittenTranscriptAndKeepsTargetOnlyRecord() throws {
        try fixture { root, source, target in
            let id = UUID().uuidString
            let original = try record(id, "local_shared", root, "first\nsecond\n", in: source)
            let updated = try record(id, "local_shared", root, "first\n", in: target)
            let targetOnly = try record(UUID().uuidString, "local_target", root, "target\n", in: target)
            let record = target.records.appendingPathComponent("local_target.json")
            var info = try History.json(History.data(record))
            info["isArchived"] = true
            try JSONSerialization.data(withJSONObject: info).write(to: record)
            let result = try History.replace(from: source, to: target, storage: root, requireClosed: {})
            XCTAssertEqual(result.updated, 1)
            XCTAssertEqual(result.kept, 1)
            XCTAssertEqual(try Data(contentsOf: updated), try Data(contentsOf: original))
            XCTAssertEqual(try History.entries(target.records).map(\.lastPathComponent).sorted(),
                           ["local_shared.json", "local_target.json"])
            XCTAssertEqual(try String(contentsOf: targetOnly, encoding: .utf8), "target\n")
            let index = target.records.appendingPathComponent("archived-sessions.idx")
            XCTAssertEqual(try History.json(History.data(index))["archived"] as? [String], ["local_target"])
            let backup = try XCTUnwrap(result.backup)
            let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: backup.appendingPathComponent("manifest.json"))) as? [[String: String]])
            let saved = try XCTUnwrap(manifest.first { $0["file"] == updated.path }?["backup"])
            XCTAssertEqual(try String(contentsOf: backup.appendingPathComponent(saved), encoding: .utf8), "first\n")
        }
    }

    func testDivergentTargetTranscriptKeepsTheTargetConversation() throws {
        try fixture { root, source, target in
            let id = UUID().uuidString
            let a = try record(id, "local_shared", root, "first\nsource\n", in: source)
            let b = try record(id, "local_shared", root, "first\ntarget\n", in: target)
            let ahead = UUID().uuidString
            _ = try record(ahead, "local_ahead", root, "first\n", in: source)
            let longer = try record(ahead, "local_ahead", root, "first\nsecond\n", in: target)
            let result = try History.replace(from: source, to: target, storage: root, requireClosed: {})
            XCTAssertEqual(result.updated, 0)
            XCTAssertEqual(result.kept, 2)
            XCTAssertEqual(try String(contentsOf: a, encoding: .utf8), "first\nsource\n")
            XCTAssertEqual(try String(contentsOf: b, encoding: .utf8), "first\ntarget\n")
            XCTAssertEqual(try String(contentsOf: longer, encoding: .utf8), "first\nsecond\n")
        }
    }

    func testFirstTransferKeepsTheSameTargetWhenProjectsIsCreated() throws {
        try fixture { root, source, _ in
            let desktop = root.appendingPathComponent("new-desktop", isDirectory: true)
            let code = root.appendingPathComponent("new-code", isDirectory: true)
            let account = UUID().uuidString
            let records = desktop.appendingPathComponent("claude-code-sessions/" + account + "/" + UUID().uuidString,
                                                         isDirectory: true)
            try FileManager.default.createDirectory(at: records, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: ["lastKnownAccountUuid": account])
                .write(to: desktop.appendingPathComponent("config.json"))
            let target = try History.location(desktop: desktop, code: code, displayName: "New")
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.projects.path))
            let id = UUID().uuidString
            _ = try record(id, "local_shared", root, "source\n", in: source)

            let result = try History.replace(from: source, to: target, storage: root, validate: {
                let current = try History.location(desktop: desktop, code: code, displayName: "New")
                guard current.projects == target.projects, current.records == target.records else {
                    throw SwitchError("Transfer endpoint changed")
                }
            }, requireClosed: {})

            XCTAssertEqual(result.updated, 1)
            XCTAssertEqual(try History.transcripts(in: target.projects)[id]?.count, 1)
            XCTAssertEqual(try History.entries(records).map(\.lastPathComponent), ["local_shared.json"])
        }
    }

    func testRepeatedReplacementBacksUpTheRecordWithoutRewritingIt() throws {
        try fixture { root, source, target in
            let id = UUID().uuidString
            _ = try record(id, "local_shared", root, "source\n", in: source)
            _ = try History.replace(from: source, to: target, storage: root, requireClosed: {})
            let file = target.records.appendingPathComponent("local_shared.json")
            let identifier = try file.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
            XCTAssertNotNil(identifier)

            let result = try History.replace(from: source, to: target, storage: root, requireClosed: {})
            let refreshed = URL(fileURLWithPath: file.path)
            let currentIdentifier = try refreshed.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
            XCTAssertEqual(identifier as? NSObject, currentIdentifier as? NSObject)
            XCTAssertEqual(result.updated, 1)

            let backup = try XCTUnwrap(result.backup)
            let manifestData = try Data(contentsOf: backup.appendingPathComponent("manifest.json"))
            let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: manifestData) as? [[String: String]])
            let saved = try XCTUnwrap(manifest.first { $0["file"]?.hasSuffix("/target/records/local_shared.json") == true }?["backup"])
            XCTAssertEqual(try Data(contentsOf: backup.appendingPathComponent(saved)), try Data(contentsOf: refreshed))
        }
    }

    func testOpenClaudeBlocksBeforeWriting() throws {
        try fixture { root, source, target in
            _ = try record(UUID().uuidString, "local_new", root, "source\n", in: source)
            XCTAssertThrowsError(try History.replace(from: source, to: target, storage: root) {
                throw SwitchError("Claude open")
            })
            XCTAssertTrue(try History.entries(target.records).isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Backups").path))
        }
    }

    func testSameTranscriptIDInDistinctProjectsKeepsBothConversations() throws {
        try fixture { root, source, target in
            let id = UUID().uuidString
            let first = root.appendingPathComponent("first")
            let second = root.appendingPathComponent("second")
            for workspace in [first, second] {
                try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
            }
            let sourceFirst = try record(id, "local_first", first, "first project\n", in: source)
            let sourceSecond = try record(id, "local_second", second, "second project\n", in: source)
            let previous = try record(id, "local_first", first, "first", in: target)

            let result = try History.replace(from: source, to: target, storage: root, requireClosed: {})

            XCTAssertEqual(result.updated, 2)
            XCTAssertNotNil(result.backup)
            XCTAssertEqual(try Data(contentsOf: previous), try Data(contentsOf: sourceFirst))
            let targetSecond = target.projects.appendingPathComponent(History.slug(second.path))
                .appendingPathComponent(id + ".jsonl")
            XCTAssertEqual(try Data(contentsOf: targetSecond), try Data(contentsOf: sourceSecond))
        }
    }

    func testConflictingSourceCopiesUseTheRecordedWorkspace() throws {
        try fixture { root, source, target in
            let id = UUID().uuidString
            _ = try record(id, "local_shared", root, "source\n", in: source)
            let targetTranscript = try record(id, "local_shared", root, "sou", in: target)
            let other = source.projects.appendingPathComponent("other")
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
            try Data("different source\n".utf8).write(to: other.appendingPathComponent(id + ".jsonl"))
            _ = try History.replace(from: source, to: target, storage: root, requireClosed: {})
            XCTAssertEqual(try String(contentsOf: targetTranscript, encoding: .utf8), "source\n")
        }
    }

    func testReplacementExcludesObsoleteCompanions() throws {
        try fixture { root, source, target in
            let id = UUID().uuidString
            let main = try record(id, "local_shared", root, "source\n", in: source)
            let destination = try record(id, "local_shared", root, "sou", in: target)
            let duplicate = source.projects.appendingPathComponent("former-project")
            try FileManager.default.createDirectory(at: duplicate, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: main, to: duplicate.appendingPathComponent(id + ".jsonl"))
            for parent in [duplicate, destination.deletingLastPathComponent()] {
                let companions = parent.appendingPathComponent(id)
                try FileManager.default.createDirectory(at: companions, withIntermediateDirectories: true)
                try Data("stale".utf8).write(to: companions.appendingPathComponent("old.jsonl"))
            }
            let result = try History.replace(from: source, to: target, storage: root, requireClosed: {})
            let obsolete = destination.deletingLastPathComponent().appendingPathComponent(id).appendingPathComponent("old.jsonl")
            XCTAssertFalse(FileManager.default.fileExists(atPath: obsolete.path))
            let backup = try XCTUnwrap(result.backup)
            let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: backup.appendingPathComponent("manifest.json"))) as? [[String: String]])
            let saved = try XCTUnwrap(manifest.first { $0["file"]?.hasSuffix("/\(id)/old.jsonl") == true }?["backup"])
            XCTAssertEqual(try String(contentsOf: backup.appendingPathComponent(saved), encoding: .utf8), "stale")
        }
    }
    func testFailureAfterTranscriptWritesRestoresOldFilesAndRemovesNewFiles() throws {
        try fixture { root, source, target in
            let id = UUID().uuidString
            let newID = UUID().uuidString
            _ = try record(id, "local_shared", root, "source\n", in: source)
            _ = try record(newID, "local_new", root, "new conversation\n", in: source)
            let old = try record(id, "local_shared", root, "sou", in: target)
            let new = old.deletingLastPathComponent().appendingPathComponent(newID + ".jsonl")
            let oldRecord = target.records.appendingPathComponent("local_shared.json")
            let originalMetadata = try Data(contentsOf: oldRecord)
            var check = 0

            XCTAssertThrowsError(try History.replace(from: source, to: target, storage: root) {
                check += 1
                if check == 5 {
                    XCTAssertEqual(try String(contentsOf: old, encoding: .utf8), "source\n")
                    XCTAssertTrue(FileManager.default.fileExists(atPath: new.path))
                    throw SwitchError("interrupted")
                }
            }) { error in
                XCTAssertEqual((error as? History.ReplacementFailure)?.destinationRestored, true)
            }
            XCTAssertEqual(try Data(contentsOf: oldRecord), originalMetadata)
            XCTAssertEqual(try String(contentsOf: old, encoding: .utf8), "sou")
            XCTAssertFalse(FileManager.default.fileExists(atPath: new.path))
            XCTAssertFalse(History.hasPendingReplacement(storage: root))
        }
    }

    func testPendingReplacementAfterClaudeReopensRecoversOnNextClosedRun() throws {
        try fixture { root, source, target in
            let id = UUID().uuidString
            _ = try record(id, "local_shared", root, "source\n", in: source)
            let targetText = try record(id, "local_shared", root, "sou", in: target)
            var check = 0
            XCTAssertThrowsError(try History.replace(from: source, to: target, storage: root) {
                check += 1
                if check >= 5 { throw SwitchError("Claude reopened") }
            }) { error in
                XCTAssertEqual((error as? History.ReplacementFailure)?.destinationRestored, false)
            }
            XCTAssertTrue(History.hasPendingReplacement(storage: root))
            XCTAssertEqual(try String(contentsOf: targetText, encoding: .utf8), "source\n")
            XCTAssertThrowsError(try History.recoverPending(storage: root) { throw SwitchError("Claude reopened") })
            XCTAssertEqual(try String(contentsOf: targetText, encoding: .utf8), "source\n")
            XCTAssertNotNil(try History.recoverPending(storage: root, requireClosed: {}))
            XCTAssertEqual(try String(contentsOf: targetText, encoding: .utf8), "sou")
            XCTAssertNil(try History.recoverPending(storage: root, requireClosed: {}))
        }
    }

    func testMissingSharedTranscriptNeverUsesOtherProjectOrStaleTarget() throws {
        try fixture { root, source, target in
            let id = UUID().uuidString
            let first = root.appendingPathComponent("first")
            let second = root.appendingPathComponent("second")
            for project in [first, second] {
                try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
            }
            let retainedSource = try record(id, "local_first", first, "first project\n", in: source)
            let absentSource = try record(id, "local_second", second, "unavailable\n", in: source)
            try FileManager.default.removeItem(at: absentSource)
            let retained = try record(id, "local_first", first, "first", in: target)
            let stale = try record(id, "local_second", second, "unrelated old transcript\n", in: target)

            let result = try History.replace(from: source, to: target, storage: root, requireClosed: {})

            XCTAssertEqual(result.updated, 2)
            XCTAssertEqual(result.skipped, 1)
            XCTAssertEqual(try Data(contentsOf: retained), try Data(contentsOf: retainedSource))
            XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
            let backup = try XCTUnwrap(result.backup)
            let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: backup.appendingPathComponent("manifest.json"))) as? [[String: String]])
            let saved = try XCTUnwrap(manifest.first { $0["file"] == stale.path }?["backup"])
            XCTAssertEqual(try String(contentsOf: backup.appendingPathComponent(saved), encoding: .utf8), "unrelated old transcript\n")
        }
    }

    func testConcurrentReplacementCannotAcquireHistoryLock() throws {
        try fixture { root, source, target in
            _ = try record(UUID().uuidString, "local_source", root, "source\n", in: source)
            try History.withReplacementLock(storage: root) {
                XCTAssertThrowsError(try History.replace(from: source, to: target, storage: root, requireClosed: {}))
            }
            XCTAssertTrue(try History.entries(target.records).isEmpty)
            XCTAssertFalse(History.hasPendingReplacement(storage: root))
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

            XCTAssertThrowsError(try History.location(desktop: root, code: root, displayName: "test"))
            try FileManager.default.createDirectory(at: account.appendingPathComponent(active), withIntermediateDirectories: true)
            XCTAssertEqual(try History.location(desktop: root, code: root, displayName: "test").records.lastPathComponent, active)
        }
    }

    func testAliasedSourceAndDestinationAreRejectedBeforeWriting() throws {
        try fixture { root, source, target in
            _ = try record(UUID().uuidString, "local_original", root, "source\n", in: source)
            let alias = root.appendingPathComponent("alias")
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: source.records)
            let aliasedTarget = History.Location(records: alias, projects: target.projects)
            XCTAssertThrowsError(try History.replace(from: source, to: aliasedTarget, storage: root, requireClosed: {}))
            XCTAssertFalse(History.hasPendingReplacement(storage: root))
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Backups").path))
        }
    }

}
