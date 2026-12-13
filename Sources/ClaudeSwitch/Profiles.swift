import AppKit
import Combine
import CoreGraphics
import Darwin
import Foundation

struct Profile: Codable, Identifiable, Equatable {
    let id: String
    let name: String

    static let standard = Profile(id: "standard", name: "‪Claude Desktop‬")
    var isStandard: Bool { id == Self.standard.id }
    var isSignedIn: Bool { accountID != nil }
    var accountID: UUID? {
        let config = desktop.appendingPathComponent("config.json")
        guard let bytes = try? History.data(config),
              let info = try? History.json(bytes),
              let id = info["lastKnownAccountUuid"] as? String else { return nil }
        return UUID(uuidString: id)
    }
    var root: URL { ProfileStore.root.appendingPathComponent("Profiles").appendingPathComponent(id) }
    var desktop: URL { isStandard ? ProfileStore.support.appendingPathComponent("Claude") : root.appendingPathComponent("Desktop") }
    var code: URL { isStandard ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude") : root.appendingPathComponent("Code") }
    var trustConfig: URL {
        let directory = isStandard ? FileManager.default.homeDirectoryForCurrentUser : code
        return directory.appendingPathComponent(".claude.json")
    }
    var pinDatabase: URL { desktop.appendingPathComponent("Local Storage/leveldb", isDirectory: true) }
}

enum ProfileStore {
    static let support = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
    static let root = support.appendingPathComponent("Claude Switch")
    static let settings = root.appendingPathComponent("profiles.json")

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
    private static let preferenceQueue = DispatchQueue(label: "local.shlomo.claude-switch.preferences")
    private static let rememberedKey = "lastDetectedAccount"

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

    static func rememberedAccount() async -> RememberedAccount? {
        await withCheckedContinuation { continuation in
            preferenceQueue.async {
                let data = UserDefaults.standard.data(forKey: rememberedKey)
                continuation.resume(returning: data.flatMap { try? JSONDecoder().decode(RememberedAccount.self, from: $0) })
            }
        }
    }

    static func remember(_ account: RememberedAccount) {
        preferenceQueue.async {
            guard let bytes = try? JSONEncoder().encode(account) else { return }
            UserDefaults.standard.set(bytes, forKey: rememberedKey)
        }
    }

    static func isClosed() async -> Bool {
        await inspect { running.isEmpty }
    }

    static func revealBackup(_ backup: URL) {
        inspectionQueue.async { NSWorkspace.shared.activateFileViewerSelecting([backup]) }
    }

    struct ActiveAccount: Equatable {
        let display: Profile
        let storage: Profile
        let accountID: UUID
    }

    struct TransferEndpoint: Equatable {
        let accountID: UUID
        let records: URL
        let projects: URL
        let trustConfig: URL?
        let pinDatabase: URL?
        let worktreeRegistry: URL?

        init(_ profile: Profile) throws {
            let location = try History.location(profile)
            guard let id = profile.accountID,
                  UUID(uuidString: location.records.deletingLastPathComponent().lastPathComponent) == id else {
                throw SwitchError("החשבון השתנה במהלך זיהוי תיקיית השיחות.")
            }
            accountID = id
            records = location.records
            projects = location.projects
            trustConfig = location.trustConfig
            pinDatabase = location.pinDatabase
            worktreeRegistry = location.worktreeRegistry
        }

        var location: History.Location {
            .init(records: records, projects: projects, trustConfig: trustConfig, pinDatabase: pinDatabase,
                  worktreeRegistry: worktreeRegistry)
        }
    }

    struct RememberedAccount: Codable, Equatable {
        let displayID: String
        let storageID: String
        let accountID: UUID

        init?(_ active: ActiveAccount) {
            guard active.storage.accountID == active.accountID else { return nil }
            accountID = active.accountID
            displayID = active.display.id
            storageID = active.storage.id
        }

        func resolve(in profiles: [Profile]) -> ActiveAccount? {
            guard let display = profiles.first(where: { $0.id == displayID }),
                  display.accountID == accountID else { return nil }
            let storage = storageID == Profile.standard.id ? Profile.standard : display
            guard storage.id == storageID, storage.accountID == accountID else { return nil }
            return ActiveAccount(display: display, storage: storage, accountID: accountID)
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

    private nonisolated static func resolveActiveAccount(_ storage: Profile, in profiles: [Profile]) -> ActiveAccount? {
        guard let accountID = storage.accountID else { return nil }
        if !storage.isStandard { return ActiveAccount(display: storage, storage: storage, accountID: accountID) }
        // The same account can be open in the default install while its history lives in a different directory.
        let matches = profiles.filter { $0.accountID == accountID }
        guard matches.count == 1, let display = matches.first else { return nil }
        return ActiveAccount(display: display, storage: storage, accountID: accountID)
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
        if let profile = profiles.first(where: { !$0.isStandard && command.contains("--user-data-dir=" + $0.desktop.path) }) {
            return profile
        }
        guard !command.contains("--user-data-dir") else { throw SwitchError("פתוח פרופיל חיצוני. סגור אותו כדי להמשיך.") }
        return .standard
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
            let accountID = candidate.accountID
            return try pids.contains { pid in
                let storage = try profile(of: pid, in: profiles)
                if storage == candidate { return true }
                return storage.isStandard && accountID != nil && storage.accountID == accountID
            }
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
                        try synchronizeSharedSettings(for: profile)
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
                    try synchronizeSharedSettings(for: profile)
                    let config = NSWorkspace.OpenConfiguration()
                    config.createsNewApplicationInstance = true
                    if !profile.isStandard {
                        for directory in [profile.desktop, profile.code] {
                            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                                    attributes: [.posixPermissions: 0o700])
                        }
                        config.arguments = ["--user-data-dir=" + profile.desktop.path]
                        config.environment = ["CLAUDE_CONFIG_DIR": profile.code.path]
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

    static func synchronizeSharedSettings(for profile: Profile) throws {
        guard !profile.isStandard else { return }
        let backups = ProfileStore.root.appendingPathComponent("Preference Backups", isDirectory: true)
        try CommitAttribution.synchronize(from: Profile.standard.code, into: profile.code,
            backups: backups.appendingPathComponent("Commit Attribution/\(profile.id)", isDirectory: true))
        try SharedHooks.synchronize(from: Profile.standard.code, into: profile.code,
            record: ProfileStore.root.appendingPathComponent("Shared Hooks/\(profile.id).json"),
            backups: backups.appendingPathComponent("Hooks/\(profile.id)", isDirectory: true))
    }
}
