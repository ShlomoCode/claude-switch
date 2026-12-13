import Foundation
import XCTest
@testable import ClaudeSwitch

final class CommitAttributionTests: XCTestCase {
    func testReadsLinkedLegacySettingsAndPreservesBooleanOptOutFields() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let shared = root.appendingPathComponent("shared")
        let profile = root.appendingPathComponent("profile")
        let backups = root.appendingPathComponent("backups")
        try files.createDirectory(at: shared, withIntermediateDirectories: true)
        let dotfile = root.appendingPathComponent("dotfile.json")
        try Data(#"{"includeCoAuthoredBy":false}"#.utf8).write(to: dotfile)
        try files.createSymbolicLink(at: shared.appendingPathComponent("settings.json"), withDestinationURL: dotfile)

        try CommitAttribution.synchronize(from: shared, into: profile, backups: backups)
        let profileFile = profile.appendingPathComponent("settings.json")
        let initial = try History.json(Data(contentsOf: profileFile))
        XCTAssertEqual(initial["attribution"] as? [String: String], ["commit": ""])

        try Data(#"{"attribution":false}"#.utf8).write(to: profileFile)
        try Data(#"{"attribution":{"commit":"Custom credit"}}"#.utf8).write(to: dotfile)
        try CommitAttribution.synchronize(from: shared, into: profile, backups: backups)
        let settings = try History.json(Data(contentsOf: profileFile))
        let attribution = try XCTUnwrap(settings["attribution"] as? [String: Any])
        XCTAssertEqual(attribution["commit"] as? String, "Custom credit")
        XCTAssertEqual(attribution["pr"] as? String, "")
        XCTAssertEqual(attribution["sessionUrl"] as? Bool, false)
    }

    func testSharedPreferenceAppliesToNewAndExistingProfiles() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let shared = root.appendingPathComponent("shared")
        let profile = root.appendingPathComponent("profile")
        let newProfile = root.appendingPathComponent("new")
        let backups = root.appendingPathComponent("backups")
        let sharedFile = shared.appendingPathComponent("settings.json")
        let profileFile = profile.appendingPathComponent("settings.json")
        for directory in [shared, profile] {
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let original = Data(#"{"attribution":{"commit":"old credit","pr":"PR credit"},"enabledPlugins":{"a@b":true}}"#.utf8)
        try original.write(to: profileFile)
        try Data(#"{"attribution":{"commit":"","pr":"different PR credit"}}"#.utf8).write(to: sharedFile)

        try CommitAttribution.synchronize(from: shared, into: profile, backups: backups)
        try CommitAttribution.synchronize(from: shared, into: newProfile, backups: backups)
        try CommitAttribution.synchronize(from: shared, into: profile, backups: backups)
        let saved = try files.contentsOfDirectory(at: backups, includingPropertiesForKeys: nil)
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(saved.first).appendingPathComponent("settings.json")), original)
        let settings = try History.json(Data(contentsOf: profileFile))
        XCTAssertEqual(settings["enabledPlugins"] as? [String: Bool], ["a@b": true])
        XCTAssertEqual(settings["attribution"] as? [String: String], ["commit": "", "pr": "PR credit"])
        let newSettings = try History.json(Data(contentsOf: newProfile.appendingPathComponent("settings.json")))
        XCTAssertEqual(newSettings["attribution"] as? [String: String], ["commit": ""])

        try Data("{}".utf8).write(to: sharedFile)
        try CommitAttribution.synchronize(from: shared, into: profile, backups: backups)
        let reset = try History.json(Data(contentsOf: profileFile))
        XCTAssertEqual(reset["attribution"] as? [String: String], ["pr": "PR credit"])
    }
}
