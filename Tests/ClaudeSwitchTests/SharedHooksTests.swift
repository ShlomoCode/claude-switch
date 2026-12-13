import Foundation
import XCTest
@testable import ClaudeSwitch

final class SharedHooksTests: XCTestCase {
    func testMirrorsSharedHooksAndKeepsProfileOwnGroups() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let shared = root.appendingPathComponent("shared")
        let profile = root.appendingPathComponent("profile")
        let record = root.appendingPathComponent("record.json")
        let backups = root.appendingPathComponent("backups")
        try files.createDirectory(at: shared, withIntermediateDirectories: true)
        try files.createDirectory(at: profile, withIntermediateDirectories: true)
        let sharedFile = shared.appendingPathComponent("settings.json")
        let profileFile = profile.appendingPathComponent("settings.json")
        func sync() throws {
            try SharedHooks.synchronize(from: shared, into: profile, record: record, backups: backups)
        }
        func commands(_ event: String) throws -> [String] {
            let settings = try History.json(Data(contentsOf: profileFile))
            let groups = (settings["hooks"] as? [String: [[String: Any]]])?[event] ?? []
            return groups.flatMap { ($0["hooks"] as? [[String: Any]] ?? []).compactMap { $0["command"] as? String } }
        }

        try Data(#"{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"keep-awake"}]},{"hooks":[{"type":"command","command":"notify"}]}]}}"#.utf8)
            .write(to: sharedFile)
        try Data(#"{"theme":"dark","hooks":{"Stop":[{"hooks":[{"type":"command","command":"profile-only"}]}]}}"#.utf8)
            .write(to: profileFile)

        try sync()
        try sync()
        XCTAssertEqual(try commands("Stop"), ["profile-only", "keep-awake", "notify"])
        XCTAssertEqual(try History.json(Data(contentsOf: profileFile))["theme"] as? String, "dark")

        try Data(#"{"hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"keep-awake"}]}]}}"#.utf8)
            .write(to: sharedFile)
        try sync()
        XCTAssertEqual(try commands("Stop"), ["profile-only"])
        XCTAssertEqual(try commands("UserPromptSubmit"), ["keep-awake"])
    }
}
