import Foundation
import XCTest
@testable import ClaudeSwitch

final class DefaultInstallTests: XCTestCase {
    private var root: URL!
    private let files = FileManager.default

    override func setUpWithError() throws {
        root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? files.removeItem(at: root)
    }

    func testAdoptionMovesTheInstallBehindALinkAndKeepsTheProfilesOwnCopy() throws {
        let link = root.appendingPathComponent("Claude")
        let desktop = root.appendingPathComponent("profile/Desktop")
        try files.createDirectory(at: link, withIntermediateDirectories: true)
        try files.createDirectory(at: desktop, withIntermediateDirectories: true)
        try Data("install".utf8).write(to: link.appendingPathComponent("config.json"))
        try Data("profile".utf8).write(to: desktop.appendingPathComponent("config.json"))

        try ProfileStore.adopt(install: link, into: desktop)

        XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: link.path), desktop.path)
        XCTAssertEqual(try Data(contentsOf: link.appendingPathComponent("config.json")), Data("install".utf8))
        let aside = try files.contentsOfDirectory(atPath: desktop.deletingLastPathComponent().path)
            .filter { $0.hasPrefix("Desktop before adoption") }
        XCTAssertEqual(aside.count, 1)
        XCTAssertEqual(try Data(contentsOf: desktop.deletingLastPathComponent()
            .appendingPathComponent(aside[0]).appendingPathComponent("config.json")), Data("profile".utf8))
    }

    func testPointingReplacesTheLinkButNeverARealInstall() throws {
        let link = root.appendingPathComponent("Claude")
        try files.createDirectory(at: link, withIntermediateDirectories: true)
        XCTAssertThrowsError(try ProfileStore.point(link, to: root.appendingPathComponent("a")))
        XCTAssertTrue(History.isDirectory(link))

        try files.removeItem(at: link)
        try ProfileStore.point(link, to: root.appendingPathComponent("a"))
        try ProfileStore.point(link, to: root.appendingPathComponent("b"))
        XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: link.path), root.appendingPathComponent("b").path)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: root.path), ["Claude"])
    }

    func testAStartWithoutArgumentsBelongsToTheLinkedProfile() throws {
        let profiles = [Profile(id: UUID().uuidString, name: "a"), Profile(id: UUID().uuidString, name: "b")]
        let link = root.appendingPathComponent("Claude")
        XCTAssertNil(ProfileStore.defaultProfile(in: profiles, link: link))
        try ProfileStore.point(link, to: profiles[1].desktop)
        XCTAssertEqual(ProfileStore.defaultProfile(in: profiles, link: link), profiles[1])
    }
}
