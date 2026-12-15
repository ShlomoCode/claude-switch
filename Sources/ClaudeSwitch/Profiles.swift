import AppKit
import Combine
import CoreGraphics
import Darwin
import Foundation

struct Profile: Codable, Identifiable, Equatable {
    let id: String
    let name: String

    var isSignedIn: Bool { accountID != nil }
    var accountID: UUID? { ProfileStore.account(in: desktop) }
    var root: URL { ProfileStore.root.appendingPathComponent("Profiles").appendingPathComponent(id) }
    var desktop: URL { root.appendingPathComponent("Desktop") }
    var pinDatabase: URL { desktop.appendingPathComponent("Local Storage/leveldb", isDirectory: true) }
}

enum ProfileStore {
    static let support = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
    static let root = support.appendingPathComponent("Claude Switch")
    static let settings = root.appendingPathComponent("profiles.json")
    /// Claude opens this folder whenever it starts without `--user-data-dir`: after an update, from the Dock or
    /// from a link. It is a link to the active profile, so every such start lands in the account chosen last.
    static let defaultDesktop = support.appendingPathComponent("Claude")

    static func load(from file: URL = settings) throws -> [Profile] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        let profiles = try JSONDecoder().decode([Profile].self, from: Data(contentsOf: file))
        let ids = profiles.compactMap { UUID(uuidString: $0.id) }
        guard ids.count == profiles.count, Set(ids).count == profiles.count else {
            throw SwitchError("קובץ הפרופילים מכיל מזהים לא תקינים.")
        }
        return profiles
    }

    static func save(_ profiles: [Profile]) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(profiles).write(to: settings, options: .atomic)
    }

    static func account(in desktop: URL) -> UUID? {
        guard let bytes = try? History.data(desktop.appendingPathComponent("config.json")),
              let info = try? History.json(bytes),
              let id = info["lastKnownAccountUuid"] as? String else { return nil }
        return UUID(uuidString: id)
    }

    /// The profile Claude opens when it starts without arguments.
    static func defaultProfile(in profiles: [Profile], link: URL = defaultDesktop) -> Profile? {
        if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: link.path) {
            let path = URL(fileURLWithPath: target, relativeTo: link.deletingLastPathComponent()).standardizedFileURL.path
            return profiles.first { $0.desktop.standardizedFileURL.path == path }
        }
        // Until it is adopted, a plain install belongs to the profile signed in to the same account.
        guard History.isDirectory(link), let account = account(in: link) else { return nil }
        let matches = profiles.filter { $0.accountID == account }
        return matches.count == 1 ? matches.first : nil
    }

    /// Moves a plain default install into its profile, so the default path can become a link. Claude must be closed.
    static func adoptDefaultInstall(_ profiles: [Profile], requireClosed: () throws -> Void) throws -> [Profile] {
        // A pending journal names files under the current layout, so it must be restored before anything moves.
        guard History.isDirectory(defaultDesktop), !History.hasPendingReplacement() else { return profiles }
        var updated = profiles
        let owner: Profile
        if let match = defaultProfile(in: profiles) {
            owner = match
        } else {
            owner = Profile(id: UUID().uuidString, name: "‪Claude Desktop‬")
            updated.append(owner)
        }
        // Earlier switches wrote records and pins into the profile's own copy; they are merged back by recency.
        // Check that the merge can run before moving anything, so a refusal leaves both copies where they were.
        var merge: (source: History.Location, target: History.Location)?
        let recorded = FileManager.default.enumerator(at: owner.desktop.appendingPathComponent("claude-code-sessions"),
                                                      includingPropertiesForKeys: nil)?
            .contains { ($0 as? URL)?.lastPathComponent.hasPrefix("local_") == true } ?? false
        if recorded, case let previous = try History.location(owner), try !History.entries(previous.records).isEmpty {
            let install = try History.location(desktop: defaultDesktop, displayName: owner.name)
            guard install.records.lastPathComponent == previous.records.lastPathComponent,
                  install.records.deletingLastPathComponent().lastPathComponent
                    == previous.records.deletingLastPathComponent().lastPathComponent else {
                throw SwitchError("ההתקנה הקיימת ו״\(owner.name)״ פתוחות בסביבות עבודה שונות. עבור באחת מהן לאותה סביבה ונסה שוב.")
            }
            merge = (previous, install)
        }
        let aside = try adopt(install: defaultDesktop, into: owner.desktop)
        if let merge, let aside {
            let relocate = { (url: URL) in URL(fileURLWithPath: aside.path + url.path.dropFirst(owner.desktop.path.count)) }
            let source = History.Location(records: relocate(merge.source.records),
                                          pinDatabase: merge.source.pinDatabase.map(relocate),
                                          worktreeRegistry: merge.source.worktreeRegistry.map(relocate))
            do {
                _ = try History.replace(from: source, to: History.location(owner), requireClosed: requireClosed)
            } catch {
                // An unfinished restore still targets the adopted layout, so only a clean failure is rolled back.
                if !History.hasPendingReplacement() {
                    try? FileManager.default.removeItem(at: defaultDesktop)
                    try? FileManager.default.moveItem(at: owner.desktop, to: defaultDesktop)
                    try? FileManager.default.moveItem(at: aside, to: owner.desktop)
                }
                throw error
            }
        }
        if updated != profiles { try save(updated) }
        return updated
    }

    /// Returns where the profile's previous copy was set aside, if it had one.
    @discardableResult
    static func adopt(install link: URL, into desktop: URL) throws -> URL? {
        let files = FileManager.default
        try files.createDirectory(at: desktop.deletingLastPathComponent(), withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        var aside: URL?
        if files.fileExists(atPath: desktop.path) {
            let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
            let previous = desktop.deletingLastPathComponent()
                .appendingPathComponent("Desktop before adoption " + stamp, isDirectory: true)
            try files.moveItem(at: desktop, to: previous)
            aside = previous
        }
        try files.moveItem(at: link, to: desktop)
        try point(link, to: desktop)
        return aside
    }

    /// Points the default path at a profile. Claude must be closed, or it would keep writing to the previous profile.
    static func point(_ link: URL, to desktop: URL) throws {
        let files = FileManager.default
        if files.fileExists(atPath: link.path), (try? files.destinationOfSymbolicLink(atPath: link.path)) == nil {
            throw SwitchError("‪\(link.path)‬ אינו קישור. פתח מחדש את ‪Claude Switch‬ כש־‪Claude‬ סגור כדי לצרף אותו לפרופיל.")
        }
        let staged = link.deletingLastPathComponent().appendingPathComponent(".claude-switch-" + UUID().uuidString)
        try files.createSymbolicLink(at: staged, withDestinationURL: desktop)
        guard rename(staged.path, link.path) == 0 else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            try? files.removeItem(at: staged)
            throw error
        }
    }
}

struct SwitchError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

enum Desktop {
    static let bundleID = "com.anthropic.claudefordesktop"
    private static var running: [NSRunningApplication] { NSRunningApplication.runningApplications(withBundleIdentifier: bundleID) }

    enum ApplicationChange {
        case activated(pid_t)
        case windowsChanged
    }

    private static let notificationQueue = DispatchQueue(label: "local.shlomo.claude-switch.notifications")

    static let applicationChanges: AnyPublisher<ApplicationChange, Never> = {
        Deferred {
            let center = NSWorkspace.shared.notificationCenter
            return Publishers.Merge3(
                center.publisher(for: NSWorkspace.didActivateApplicationNotification),
                center.publisher(for: NSWorkspace.didLaunchApplicationNotification),
                center.publisher(for: NSWorkspace.didTerminateApplicationNotification)
            )
        }
        .subscribe(on: notificationQueue)
        .receive(on: notificationQueue)
        .compactMap { note -> ApplicationChange? in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier == bundleID else { return nil }
            return note.name == NSWorkspace.didActivateApplicationNotification
                ? .activated(app.processIdentifier) : .windowsChanged
        }
        .receive(on: DispatchQueue.main)
        .eraseToAnyPublisher()
    }()

    static func isClosed() async -> Bool {
        await inspect { running.isEmpty }
    }

    static func revealBackup(_ backup: URL) {
        inspectionQueue.async { NSWorkspace.shared.activateFileViewerSelecting([backup]) }
    }

    struct ActiveAccount: Equatable {
        let profile: Profile
        let accountID: UUID
    }

    struct TransferEndpoint: Equatable {
        let accountID: UUID
        let records: URL
        let pinDatabase: URL?
        let worktreeRegistry: URL?

        init(_ profile: Profile) throws {
            let location = try History.location(profile)
            let settings = try History.profileSettings(desktop: profile.desktop, displayName: profile.name)
            guard let account = settings["lastKnownAccountUuid"] as? String, let id = UUID(uuidString: account),
                  UUID(uuidString: location.records.deletingLastPathComponent().lastPathComponent) == id else {
                throw SwitchError("החשבון השתנה במהלך זיהוי תיקיית השיחות.")
            }
            accountID = id
            records = location.records
            pinDatabase = location.pinDatabase
            worktreeRegistry = location.worktreeRegistry
        }

        var location: History.Location {
            .init(records: records, pinDatabase: pinDatabase, worktreeRegistry: worktreeRegistry)
        }
    }

    private nonisolated static let inspectionQueue = DispatchQueue(
        label: "local.shlomo.claude-switch.inspection", qos: .userInitiated, attributes: .concurrent
    )

    nonisolated static func inspect<Value: Sendable>(
        _ operation: @escaping @Sendable () throws -> Value
    ) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            inspectionQueue.async { continuation.resume(with: Result(catching: operation)) }
        }
    }

    nonisolated static func inspect<Value: Sendable>(
        _ operation: @escaping @Sendable () -> Value
    ) async -> Value {
        await withCheckedContinuation { continuation in
            inspectionQueue.async { continuation.resume(returning: operation()) }
        }
    }

    static func activeAccount(in profiles: [Profile], lastFocusedPID: pid_t?) async throws -> ActiveAccount? {
        try await inspect {
            let applications = running
            let pids = applications.map(\.processIdentifier)
            guard !pids.isEmpty else { return nil }
            let preferredPID = applications.first(where: \.isActive)?.processIdentifier ?? lastFocusedPID
            let openProfiles = try pids.map { (pid: $0, profile: try profile(of: $0, in: profiles)) }
            var focused = openProfiles.first { $0.pid == preferredPID }
            if focused == nil, openProfiles.count > 1 {
                let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                    as? [[String: Any]] ?? []
                focused = windows.lazy.compactMap { window in
                    guard window[kCGWindowLayer as String] as? Int == 0,
                          let pid = window[kCGWindowOwnerPID as String] as? pid_t else { return nil }
                    return openProfiles.first { $0.pid == pid }
                }.first
            }
            if let focused, focused.profile.isSignedIn {
                return resolveActiveAccount(focused.profile, in: profiles)
            }
            let signedIn = openProfiles.filter { $0.profile.isSignedIn }
            guard signedIn.count == 1, let only = signedIn.first else { return nil }
            return resolveActiveAccount(only.profile, in: profiles)
        }
    }

    private nonisolated static func resolveActiveAccount(_ profile: Profile, in profiles: [Profile]) -> ActiveAccount? {
        profile.accountID.map { ActiveAccount(profile: profile, accountID: $0) }
    }

    private nonisolated static func profile(of pid: pid_t, in profiles: [Profile]) throws -> Profile {
        let ps = Process()
        let output = Pipe()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-ww", "-p", String(pid), "-o", "command="]
        ps.standardOutput = output
        try ps.run()
        let command = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        ps.waitUntilExit()
        guard ps.terminationStatus == 0 else { throw SwitchError("לא ניתן לזהות איזה חשבון פתוח.") }
        if let profile = profiles.first(where: { command.contains("--user-data-dir=" + $0.desktop.path) }) {
            return profile
        }
        guard !command.contains("--user-data-dir") else { throw SwitchError("פתוח פרופיל חיצוני. סגור אותו כדי להמשיך.") }
        guard let profile = ProfileStore.defaultProfile(in: profiles) else {
            throw SwitchError("פתוחה התקנה של ‪Claude‬ שאינה שייכת לאף חשבון ברשימה.")
        }
        return profile
    }

    static func quit() async throws {
        await inspect { for app in running { _ = app.terminate() } }
        for _ in 0..<100 {
            let closed = await inspect { running.isEmpty && (try? requireClosed()) != nil }
            if closed { return }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw SwitchError("‪Claude‬ עדיין פתוח. סיים פעילות פתוחה ונסה שוב.")
    }

    static func otherApplications(than target: Profile, known profiles: [Profile]) async throws -> [NSRunningApplication] {
        try await inspect {
            try running.filter { app in
                guard !app.isTerminated else { return false }
                return try profile(of: app.processIdentifier, in: profiles) != target
            }
        }
    }

    static func prepareGoogleSignIn(_ target: Profile, known profiles: [Profile]) async throws {
        let others = try await otherApplications(than: target, known: profiles)
        await inspect { for app in others { _ = app.terminate() } }
        for _ in 0..<100 {
            if try await otherApplications(than: target, known: profiles).isEmpty {
                try await open(target, known: profiles)
                return
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw SwitchError("חלון אחר של ‪Claude‬ עדיין פתוח. סיים בו את הפעילות ונסה שוב.")
    }

    static func isOpen(_ candidate: Profile, known profiles: [Profile]) async throws -> Bool {
        try await inspect {
            let pids = running.map(\.processIdentifier)
            return try pids.contains { try profile(of: $0, in: profiles) == candidate }
        }
    }

    nonisolated static func isClaudeExecutable(_ command: String) -> Bool {
        let components = command.split(separator: "/")
        guard let name = components.last else { return false }
        if components.count == 1 { return name == "Claude" || name.hasPrefix("Claude Helper") }
        guard let bundle = components.lastIndex(of: "Claude.app"), bundle + 1 < components.count,
              components[bundle + 1] == "Contents" else { return false }
        return name == "Claude" || name.hasPrefix("Claude Helper")
    }

    nonisolated static func requireClosed() throws {
        var query = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        let queryCount = UInt32(query.count)
        let stride = MemoryLayout<kinfo_proc>.stride
        var size = 0
        guard sysctl(&query, queryCount, nil, &size, nil, 0) == 0, size >= stride else {
            throw SwitchError("לא ניתן לבדוק אם ‪Claude‬ סגור.")
        }
        // Leave room for processes spawned between the size query and the snapshot.
        var processes = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 32)
        let status = processes.withUnsafeMutableBytes { bytes in
            size = bytes.count
            return sysctl(&query, queryCount, bytes.baseAddress, &size, nil, 0)
        }
        guard status == 0, size >= stride, size.isMultiple(of: stride) else {
            throw SwitchError("לא ניתן לבדוק אם ‪Claude‬ סגור.")
        }
        if processes.prefix(size / stride).contains(where: isRunningClaudeProcess) {
            throw SwitchError("תהליך של ‪Claude‬ עדיין פעיל.")
        }
    }

    nonisolated static func isRunningClaudeProcess(_ process: kinfo_proc) -> Bool {
        guard process.kp_proc.p_stat != SZOMB else { return false }
        var command = process.kp_proc.p_comm
        let name = withUnsafeBytes(of: &command) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
        guard isClaudeExecutable(name) else { return false }
        var path = [CChar](repeating: 0, count: 4096)
        let length = proc_pidpath(process.kp_proc.p_pid, &path, UInt32(path.count))
        return length <= 0 || isClaudeExecutable(String(cString: path))
    }

    static func open(_ profile: Profile, known profiles: [Profile]) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            inspectionQueue.async {
                do {
                    if let app = running.first(where: { app in
                        !app.isTerminated && (try? Self.profile(of: app.processIdentifier, in: profiles)) == profile
                    }) {
                        guard app.isActive || app.activate() else {
                            throw SwitchError("חלון החשבון ״\(profile.name)״ כבר פתוח, אבל לא הצלחתי להעביר אליו את המיקוד.")
                        }
                        continuation.resume()
                        return
                    }
                    let workspace = NSWorkspace.shared
                    guard let url = workspace.urlForApplication(withBundleIdentifier: bundleID) else {
                        throw SwitchError("לא נמצאה התקנה של ‪Claude Desktop‬.")
                    }
                    let config = NSWorkspace.OpenConfiguration()
                    config.createsNewApplicationInstance = true
                    // Only a profile other than the default one needs the argument; every profile shares ~/.claude.
                    if ProfileStore.defaultProfile(in: profiles) != profile {
                        try FileManager.default.createDirectory(at: profile.desktop, withIntermediateDirectories: true,
                                                                attributes: [.posixPermissions: 0o700])
                        config.arguments = ["--user-data-dir=" + profile.desktop.path]
                    }
                    workspace.openApplication(at: url, configuration: config) { _, error in
                        if let error { continuation.resume(throwing: error) }
                        else { continuation.resume() }
                    }
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

}
