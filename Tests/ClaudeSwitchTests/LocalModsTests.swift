import Foundation
import XCTest
@testable import ClaudeSwitch

final class LocalModsTests: XCTestCase {
    func testSelectsEnabledLocalUserModsWithoutReenablingTargetOverride() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let target = root.appendingPathComponent("target")
        let market = root.appendingPathComponent("market")
        let first = "balances@own-mods"
        let disabled = "voice@own-mods"

        func write(_ value: [String: Any], to file: URL) throws {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: value).write(to: file)
        }
        try write(["enabledPlugins": [first: true, disabled: true, "network@remote": true]],
                  to: source.appendingPathComponent("settings.json"))
        try write(["enabledPlugins": [disabled: false]], to: target.appendingPathComponent("settings.json"))
        try write(["plugins": [first: [["scope": "user"]], disabled: [["scope": "user"]],
                               "network@remote": [["scope": "user"]]]],
                  to: source.appendingPathComponent("plugins/installed_plugins.json"))
        try write(["own-mods": ["source": ["source": "directory", "path": market.path]],
                   "remote": ["source": ["source": "url", "url": "https://example.invalid"]]],
                  to: source.appendingPathComponent("plugins/known_marketplaces.json"))
        try write(["name": "own-mods", "plugins": [["name": "balances", "source": "./balances"],
                                                      ["name": "voice", "source": "./voice"]]],
                  to: market.appendingPathComponent(".claude-plugin/marketplace.json"))

        XCTAssertEqual(try LocalMods.pending(from: [source], into: target).map(\.key), [first])
    }
}
