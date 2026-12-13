import CryptoKit
import Foundation
import XCTest
@testable import ClaudeSwitch

final class WorkspaceTrustTests: XCTestCase {
    private let flag = "hasTrustDialogAccepted"

    private func withPaths(_ test: (URL, History.Location, History.Location) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func location(_ name: String) throws -> History.Location {
            let base = root.appendingPathComponent(name)
            let records = base.appendingPathComponent("records")
            try FileManager.default.createDirectory(at: records, withIntermediateDirectories: true)
            return .init(records: records, projects: base.appendingPathComponent("projects"),
                         trustConfig: base.appendingPathComponent(".claude.json"))
        }
        try test(root, location("source"), location("target"))
    }

    private func write(_ object: [String: Any], to url: URL) throws {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: url)
    }

    private func record(_ name: String, workspace: URL, in location: History.Location) throws {
        try write(["sessionId": name, "cwd": workspace.path],
                  to: location.records.appendingPathComponent(name + ".json"))
    }

    func testTransferRetainsTrustForAnArchivedProjectAndItsLinkedCheckout() throws {
        try withPaths { root, source, target in
            let project = root.appendingPathComponent("project", isDirectory: true)
            let checkout = root.appendingPathComponent("worktree", isDirectory: true)
            for folder in [project, checkout] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            try write(["sessionId": "local_archived", "cwd": project.path, "isArchived": true],
                      to: source.records.appendingPathComponent("local_archived.json"))
            try write(["sessionId": "local_checkout", "cwd": checkout.path, "originCwd": project.path],
                      to: source.records.appendingPathComponent("local_checkout.json"))
            try write(["projects": [project.path: [flag: true]]], to: XCTUnwrap(source.trustConfig))

            let result = try History.replace(from: source, to: target, storage: root, requireClosed: {})

            XCTAssertEqual(result.trustedWorkspaces, 1)
            let settings = try History.json(History.data(XCTUnwrap(target.trustConfig)))
            let projects = try XCTUnwrap(settings["projects"] as? [String: [String: Any]])
            XCTAssertEqual(projects[project.path]?[flag] as? Bool, true)
            XCTAssertNil(projects[checkout.path])
        }
    }

    func testTransferCopiesOnlyExistingExplicitApprovalsAndBacksUpDestination() throws {
        try withPaths { root, source, target in
            let approved = root.appendingPathComponent("approved")
            let other = root.appendingPathComponent("not-transferred")
            let numeric = root.appendingPathComponent("numeric")
            let gone = root.appendingPathComponent("gone")
            let alias = root.appendingPathComponent("alias")
            for folder in [approved, other, numeric] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: approved)
            let input = try XCTUnwrap(source.trustConfig)
            let output = try XCTUnwrap(target.trustConfig)
            try record("local_accepted", workspace: approved, in: source)
            try record("local_numeric", workspace: numeric, in: source)
            try record("local_recovered", workspace: gone, in: source)
            try write(["projects": [
                approved.path: [flag: true, "allowedTools": ["source tool"]],
                other.path: [flag: true],
                numeric.path: [flag: 1],
                gone.path: [flag: true],
                alias.path: [flag: true],
                FileManager.default.homeDirectoryForCurrentUser.path: [flag: true],
                "ssh:remote:/repo": [flag: true]
            ], "sourceOnly": "must not copy"], to: input)
            try write(["projects": [approved.path: [flag: false, "allowedTools": ["destination tool"]]],
                       "destinationOnly": "keep"], to: output)
            let previous = try Data(contentsOf: output)

            let result = try History.replace(from: source, to: target, storage: root, requireClosed: {})

            XCTAssertEqual(result.trustedWorkspaces, 2)
            let settings = try History.json(Data(contentsOf: output))
            let projects = try XCTUnwrap(settings["projects"] as? [String: [String: Any]])
            XCTAssertEqual(Set(projects.keys), [approved.path, other.path])
            XCTAssertEqual(projects[approved.path]?[flag] as? Bool, true)
            XCTAssertEqual(projects[approved.path]?["allowedTools"] as? [String], ["destination tool"])
            XCTAssertEqual(settings["destinationOnly"] as? String, "keep")
            XCTAssertNil(settings["sourceOnly"])
            let mode = try FileManager.default.attributesOfItem(atPath: output.path)[.posixPermissions] as? Int
            XCTAssertEqual(mode, 0o600)
            let backup = try XCTUnwrap(result.backup)
            let manifest = try XCTUnwrap(JSONSerialization.jsonObject(
                with: Data(contentsOf: backup.appendingPathComponent("manifest.json"))
            ) as? [[String: String]])
            let saved = try XCTUnwrap(manifest.first { $0["file"] == output.path }?["backup"])
            XCTAssertEqual(try Data(contentsOf: backup.appendingPathComponent(saved)), previous)
        }
    }

    func testFailureAfterTrustWriteRemovesNewDestinationConfig() throws {
        try withPaths { root, source, target in
            let input = try XCTUnwrap(source.trustConfig)
            let output = try XCTUnwrap(target.trustConfig)
            try record("local_accepted", workspace: root, in: source)
            try write(["projects": [root.path: [flag: true]]], to: input)

            XCTAssertThrowsError(try History.replace(from: source, to: target, storage: root, validate: {
                if FileManager.default.fileExists(atPath: output.path) {
                    throw SwitchError("Injected failure after writing trust")
                }
            }, requireClosed: {})) { error in
                XCTAssertEqual((error as? History.ReplacementFailure)?.destinationRestored, true)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
            XCTAssertTrue(try History.entries(target.records).isEmpty)
            XCTAssertFalse(History.hasPendingReplacement(storage: root))
        }
    }

    func testRecoveryPreservesIndependentlyEditedDestinationConfig() throws {
        try withPaths { root, _, target in
            let destination = try XCTUnwrap(target.trustConfig)
            let previous = Data("previous config".utf8)
            let transfer = Data("trust update by the switcher".utf8)
            let external = Data("config edited after an interrupted transfer".utf8)
            let backup = root.appendingPathComponent("backup")
            try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
            try previous.write(to: backup.appendingPathComponent("0"))
            try external.write(to: destination)
            try History.savePending(.init(backup: backup, files: [
                .init(destination: destination, savedName: "0", writtenDigest: Data(SHA256.hash(data: transfer)))
            ]), storage: root)

            _ = try History.recoverPending(storage: root, requireClosed: {})

            XCTAssertEqual(try Data(contentsOf: destination), external)
            XCTAssertFalse(History.hasPendingReplacement(storage: root))
        }
    }

    func testMissingSourceTrustConfigDoesNotPreventConversationTransfer() throws {
        try withPaths { root, source, target in
            let targetConfig = try XCTUnwrap(target.trustConfig)
            try record("local_without_config", workspace: root, in: source)

            let result = try History.replace(from: source, to: target, storage: root, requireClosed: {})

            XCTAssertEqual(result.updated, 1)
            XCTAssertEqual(result.trustedWorkspaces, 0)
            XCTAssertFalse(FileManager.default.fileExists(atPath: targetConfig.path))
        }
    }

    func testDoesNotImportApprovalsThroughALinkedSourceConfig() throws {
        try withPaths { root, source, target in
            let unrelated = root.appendingPathComponent("unrelated.json")
            try write(["projects": [root.path: [flag: true]]], to: unrelated)
            try FileManager.default.createSymbolicLink(at: XCTUnwrap(source.trustConfig), withDestinationURL: unrelated)
            try record("local_session", workspace: root, in: source)

            XCTAssertThrowsError(try History.replace(from: source, to: target, storage: root, requireClosed: {}))
            XCTAssertTrue(try History.entries(target.records).isEmpty)
        }
    }
}
