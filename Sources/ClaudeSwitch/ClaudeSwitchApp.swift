import SwiftUI

@main
struct ClaudeSwitchApp: App {
    var body: some Scene {
        Window("מעבר בין חשבונות", id: "switch") { SwitchView() }
            .defaultSize(width: 790, height: 530)
    }
}

struct SwitchView: View {
    @State private var profiles: [Profile] = []
    @State private var profilesLoaded = false
    @State private var recoveryPending = false
    @State private var selection = ""
    @State private var name = ""
    @State private var adding = false
    @State private var busy = false
    @State private var error: String?
    @State private var backup: URL?
    @State private var undoBackup: URL?
    @State private var confirmingUndo = false
    @State private var confirmingPrune = false
    @State private var lastFocusedPID: pid_t?
    @State private var currentAccount: Desktop.ActiveAccount?
    @State private var sourceIsClosed = false
    @State private var pendingProfiles: Set<String> = []
    @State private var removal: Profile?
    @State private var googleSignIn: Profile?
    @State private var status: String?
    @State private var transferProgress: History.Progress?
    @State private var refreshRequested = false
    @State private var refreshing = false

    var body: some View {
        SwitchDashboard(
            accounts: profiles, current: currentAccount?.display, sourceIsClosed: sourceIsClosed, pending: pendingProfiles, selection: $selection,
            profilesLoaded: profilesLoaded, recoveryPending: recoveryPending, busy: busy,
            status: status, transferProgress: transferProgress, backup: backup,
            reload: loadProfiles,
            recover: recoverHistory,
            undo: undoBackup == nil ? nil : { confirmingUndo = true },
            prune: { confirmingPrune = true },
            add: { name = ""; adding = true },
            remove: { removal = $0 },
            open: { launch($0, replace: false) },
            signIn: { launch($0, replace: false) },
            retrySignIn: { requestGoogleSignIn($0) },
            replace: { launch($0, replace: true) }
        )
        .frame(minWidth: 630, minHeight: 470)
        .environment(\.layoutDirection, .rightToLeft)
        .onAppear(perform: loadProfiles)
        .onReceive(Desktop.applicationChanges) { change in
            if case let .activated(pid) = change { lastFocusedPID = pid }
            refreshCurrent()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshCurrent()
        }
        .sheet(isPresented: $adding) {
            VStack(alignment: .leading, spacing: 16) {
                Text("הוסף חשבון").font(.headline)
                TextField("שם לתצוגה, למשל עבודה", text: $name)
                Text("התחבר בחלון שייפתח וצור בו שיחת ‪Code‬ אחת. אחר כך תוכל להעביר אליו את ההיסטוריה.")
                    .fixedSize(horizontal: false, vertical: true).foregroundStyle(.secondary)
                Text("אם החזרה מהדפדפן נתקעת, השתמש באפשרות לסגור חלונות אחרים ולנסות שוב.")
                    .fixedSize(horizontal: false, vertical: true).foregroundStyle(.secondary)
                HStack {
                    Button("ביטול", role: .cancel) { adding = false }
                    Spacer()
                    Button("הוסף ופתח") { add() }.keyboardShortcut(.defaultAction)
                        .disabled(busy || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(22)
            .frame(width: 360)
            .environment(\.layoutDirection, .rightToLeft)
        }
        .alert("הפעולה נעצרה", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("סגור", role: .cancel) { error = nil }
        } message: { Text(error ?? "") }
        .confirmationDialog("לבטל את מעבר השיחות האחרון?", isPresented: $confirmingUndo, titleVisibility: .visible) {
            Button("שחזר את מצב היעד מהגיבוי", role: .destructive) { undoLastTransfer() }
            Button("ביטול", role: .cancel) {}
        } message: {
            Text("סגור את ‪Claude‬ לפני השחזור. שינוי בקבצי היעד מאז המעבר יעצור את הביטול.")
        }
        .confirmationDialog("למחוק גיבויים ישנים?", isPresented: $confirmingPrune, titleVisibility: .visible) {
            Button("מחק גיבויים ישנים", role: .destructive) { pruneBackups() }
            Button("ביטול", role: .cancel) {}
        } message: {
            Text("יישמרו 20 הגיבויים האחרונים. גיבויים ישנים יותר יימחקו לצמיתות.")
        }
        .confirmationDialog("להסיר את החשבון מהרשימה?",
                            isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
                            titleVisibility: .visible, presenting: removal) { profile in
            Button("הסר את ״\(profile.name)״", role: .destructive) { remove(profile) }
            Button("ביטול", role: .cancel) {}
        } message: { _ in
            Text("נתוני החשבון והשיחות יישארו בתיקייה המקומית.")
        }
        .alert("לסגור את חלונות ‪Claude‬ האחרים?", isPresented: Binding(
            get: { googleSignIn != nil }, set: { if !$0 { googleSignIn = nil } }
        ), presenting: googleSignIn) { profile in
            Button("סגור והמשך להתחברות") { prepareGoogleSignIn(profile) }
            Button("ביטול", role: .cancel) {}
        } message: { profile in
            Text("השאר רק את ״\(profile.name)״ פתוח כדי שקישור ההתחברות מהדפדפן יגיע לחלון הנכון. סיים קודם עבודה בחלונות האחרים.")
        }
    }

    private func loadProfiles() {
        guard !busy else { return }
        busy = true
        Task { @MainActor in
            defer { finishOperation() }
            do {
                profiles = try await Desktop.inspect { try ProfileStore.load() }
                profilesLoaded = true
                if !profiles.contains(where: { $0.id == selection }) { selection = "" }
            } catch {
                profilesLoaded = false
                self.error = "טעינת רשימת החשבונות נכשלה. \(error.localizedDescription)"
            }
            recoveryPending = await Desktop.inspect { History.hasPendingReplacement() }
            if recoveryPending, await Desktop.isClosed() { await runRecovery() }
        }
    }

    private func canStart(for profile: Profile) -> Bool {
        profilesLoaded && !recoveryPending && !busy && profiles.contains(profile)
    }

    private func checkPendingRecovery() async throws {
        recoveryPending = await Desktop.inspect { History.hasPendingReplacement() }
        if recoveryPending {
            throw SwitchError("יש לשחזר את המעבר שנקטע לפני פעולה נוספת.")
        }
    }

    private func finishOperation() {
        busy = false
        refreshCurrent()
    }

    private func requestGoogleSignIn(_ profile: Profile) {
        guard canStart(for: profile) else { return }
        busy = true
        Task { @MainActor in
            defer { finishOperation() }
            do {
                try await checkPendingRecovery()
                let signedIn = await Desktop.inspect { profile.isSignedIn }
                let needsClosing = signedIn ? false : try await !Desktop.otherApplications(than: profile, known: profiles).isEmpty
                if !needsClosing {
                    try await openProfile(profile)
                } else {
                    googleSignIn = profile
                }
            } catch { self.error = error.localizedDescription }
        }
    }

    private func prepareGoogleSignIn(_ profile: Profile) {
        guard canStart(for: profile) else { return }
        busy = true
        status = "מכין את חלון ההתחברות…"
        Task { @MainActor in
            defer { finishOperation() }
            do {
                try await checkPendingRecovery()
                let signedIn = await Desktop.inspect { profile.isSignedIn }
                if signedIn {
                    try await openProfile(profile)
                } else {
                    try await Desktop.prepareGoogleSignIn(profile, known: profiles)
                    status = "בחלון של ״\(profile.name)״ לחץ על ‪Continue with Google‬."
                }
            } catch {
                status = "פתיחת חלון ההתחברות נעצרה."
                self.error = error.localizedDescription
            }
        }
    }

    private func remove(_ profile: Profile) {
        guard canStart(for: profile), !profile.isStandard else { return }
        busy = true
        let known = profiles
        let remaining = known.filter { $0.id != profile.id }
        Task { @MainActor in
            defer { finishOperation() }
            do {
                try await checkPendingRecovery()
                guard try await !Desktop.isOpen(profile, known: known) else {
                    throw SwitchError("סגור את חלון ‪Claude‬ של ״\(profile.name)״ לפני ההסרה.")
                }
                try await Desktop.inspect { try ProfileStore.save(remaining) }
                profiles = remaining
                if selection == profile.id { selection = "" }
                status = "החשבון ״\(profile.name)״ הוסר מהרשימה."
            } catch { self.error = error.localizedDescription }
        }
    }

    private func sourceAccount(closed: Bool) async throws -> Desktop.ActiveAccount? {
        let known = profiles
        if closed {
            let remembered = await Desktop.rememberedAccount()
            return await Desktop.inspect { remembered?.resolve(in: known) }
        }
        return try await Desktop.activeAccount(in: known, lastFocusedPID: lastFocusedPID)
    }

    private func refreshCurrent() {
        refreshRequested = true
        guard !busy, !refreshing else { return }
        refreshing = true
        Task { @MainActor in
            defer { refreshing = false }
            while refreshRequested && !busy {
                refreshRequested = false
                let known = profiles
                let focusedPID = lastFocusedPID
                let remembered = await Desktop.rememberedAccount()
                let closed = await Desktop.isClosed()
                let live = closed ? nil : try? await Desktop.activeAccount(in: known, lastFocusedPID: focusedPID)
                let snapshot = await Desktop.inspect {
                    let source = closed ? remembered?.resolve(in: known) : live
                    let latest = live.flatMap(Desktop.RememberedAccount.init)
                    return (source: source, remembered: latest,
                            pending: Set(known.filter { !$0.isSignedIn }.map(\.id)),
                            recoveryPending: History.hasPendingReplacement())
                }
                let stillClosed = await Desktop.isClosed()
                guard !busy, !refreshRequested else { continue }
                guard closed == stillClosed else {
                    refreshRequested = true
                    continue
                }
                sourceIsClosed = closed
                currentAccount = snapshot.source
                if let latest = snapshot.remembered, latest != remembered { Desktop.remember(latest) }
                pendingProfiles = snapshot.pending
                recoveryPending = snapshot.recoveryPending
            }
        }
    }

    private func add() {
        let displayName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard profilesLoaded, !recoveryPending, !busy, !displayName.isEmpty else { return }
        busy = true
        let profile = Profile(id: UUID().uuidString, name: displayName)
        let updated = profiles + [profile]
        Task { @MainActor in
            defer { finishOperation() }
            do {
                try await checkPendingRecovery()
                try await Desktop.inspect { try ProfileStore.save(updated) }
                profiles = updated
                selection = profile.id
                adding = false
                try await openProfile(profile)
            } catch { self.error = error.localizedDescription }
        }
    }

    private func openProfile(_ profile: Profile) async throws {
        try await Desktop.open(profile, known: profiles)
        status = await Desktop.inspect { profile.isSignedIn }
            ? "נפתח החשבון ״\(profile.name)״."
            : "בחלון של ״\(profile.name)״ לחץ על ‪Continue with Google‬."
    }

    private func launch(_ target: Profile, replace: Bool) {
        guard canStart(for: target) else { return }
        let expectedSource = currentAccount
        busy = true
        backup = nil
        status = "בודק את החשבונות…"
        Task { @MainActor in
            defer { finishOperation() }
            var reopen: Profile?
            do {
                try await checkPendingRecovery()
                if !replace {
                    try await openProfile(target)
                    return
                }
                let closed = await Desktop.isClosed()
                let focusedPID = lastFocusedPID
                let source = try await sourceAccount(closed: closed)
                guard source == expectedSource else {
                    throw SwitchError("חשבון המקור השתנה. בדוק את הסימון ולחץ שוב.")
                }
                guard let source else {
                    throw SwitchError("פתח את החשבון שממנו אתה עובר, ואז בחר את חשבון היעד.")
                }
                guard source.display != target else {
                    status = "החשבון שבחרת כבר מוגדר כמקור."
                    return
                }
                let (from, to) = try await Desktop.inspect {
                    (try Desktop.TransferEndpoint(source.storage), try Desktop.TransferEndpoint(target))
                }
                let stillClosed = await Desktop.isClosed()
                guard source.accountID == from.accountID, focusedPID == lastFocusedPID, closed == stillClosed else {
                    throw SwitchError("חשבון המקור השתנה. בדוק את הסימון ולחץ שוב.")
                }

                if !closed {
                    reopen = source.storage
                    status = "סוגר את ‪Claude‬…"
                    try await Desktop.quit()
                }
                try await Desktop.inspect {
                    try Desktop.requireClosed()
                    try Desktop.synchronizeSharedSettings(for: target)
                }
                status = "מתקין מודים מקומיים בפרופיל היעד…"
                let modStatus: String
                do {
                    let mods = try await Desktop.inspect {
                        try Desktop.requireClosed()
                        return try LocalMods.install(from: [source.storage.code], into: target.code)
                    }
                    modStatus = mods > 0 ? " הותקנו \(mods) מודים מקומיים." : ""
                } catch {
                    modStatus = " התקנת המודים נעצרה. \(error.localizedDescription)"
                }
                status = "מגבה ומחליף את השיחות…"
                let result = try await replaceHistory(from: from, source: source, to: to, target: target)
                backup = result.backup
                undoBackup = result.backup
                var summary = "נפתח החשבון ״\(target.name)״. הועברו \(result.updated) רשומות שיחה."
                if result.skipped > 0 { summary += " ב־\(result.skipped) רשומות לא נמצא תמלול מקומי." }
                if result.kept > 0 { summary += " נשמרו \(result.kept) שיחות שבחשבון היעד יש בהן תוכן שאין במקור." }
                if result.trustedWorkspaces > 0 {
                    summary += " הועברו אישורי אמון ל־\(result.trustedWorkspaces) פרויקטים."
                }
                if result.restoredPins > 0 { summary += " עודכנו נתוני הנעיצות של \(result.restoredPins) שיחות." }
                summary += modStatus
                summary += " לצפייה בשיחות, בחר בלשונית ‪Code‬."
                status = "פותח את החשבון שבחרת…"
                do {
                    try await Desktop.open(target, known: profiles)
                    try await verifyOpenedTarget(target, expected: to.accountID)
                    status = summary
                } catch {
                    status = "השיחות הועברו ל״\(target.name)״, אך פתיחת החשבון נכשלה."
                    self.error = error.localizedDescription
                }
            } catch {
                await reportHistoryFailure(error)
                if !recoveryPending, let reopen, await Desktop.isClosed() {
                    try? await Desktop.open(reopen, known: profiles)
                }
            }
        }
    }

    private func replaceHistory(from: Desktop.TransferEndpoint, source: Desktop.ActiveAccount,
                                to: Desktop.TransferEndpoint, target: Profile) async throws -> History.Result {
        let (updates, continuation) = AsyncStream<History.Progress>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let monitor = Task { @MainActor in
            for await progress in updates {
                guard !Task.isCancelled else { return }
                transferProgress = progress
            }
        }
        defer {
            monitor.cancel()
            transferProgress = nil
        }
        let result = try await Desktop.inspect {
            defer { continuation.finish() }
            var sampler = TransferProgressSampler()
            return try History.replace(from: from.location, to: to.location, progress: { progress in
                if sampler.shouldPublish(progress) { continuation.yield(progress) }
            }, validate: {
                guard source.display.accountID == from.accountID,
                      try Desktop.TransferEndpoint(source.storage) == from,
                      try Desktop.TransferEndpoint(target) == to else {
                    throw SwitchError("חשבון המקור, היעד או תיקיית השיחות השתנו במהלך המעבר.")
                }
            }, requireClosed: Desktop.requireClosed)
        }
        await monitor.value
        return result
    }

    private func verifyOpenedTarget(_ target: Profile, expected: UUID) async throws {
        for _ in 0..<20 {
            if try await Desktop.isOpen(target, known: profiles) {
                let identity = await Desktop.inspect { target.accountID }
                guard identity == expected else {
                    throw SwitchError("נפתח חלון שהחשבון בו אינו חשבון היעד.")
                }
                return
            }
            try await Task.sleep(for: .milliseconds(150))
        }
        throw SwitchError("לא זוהה חלון פתוח של חשבון היעד.")
    }

    private func recoverHistory() {
        guard !busy else { return }
        busy = true
        Task { @MainActor in
            defer { finishOperation() }
            guard await Desktop.isClosed() else { return }
            await runRecovery()
        }
    }

    private func runRecovery() async {
        status = "משחזר העברה שנקטעה…"
        do {
            let restored = try await Desktop.inspect {
                try History.recoverPending(requireClosed: Desktop.requireClosed)
            }
            if let restored {
                backup = restored
                status = "רשימת היעד שוחזרה למצב שלפני המעבר."
            } else {
                status = nil
            }
        } catch {
            await reportHistoryFailure(error)
        }
    }

    private func reportHistoryFailure(_ error: Error) async {
        recoveryPending = await Desktop.inspect { History.hasPendingReplacement() }
        if let failure = error as? History.ReplacementFailure {
            backup = failure.backup
            status = failure.destinationRestored ? "המעבר נעצר והיעד שוחזר."
                : "שחזור היעד ממתין."
        } else {
            status = "הפעולה נעצרה."
        }
        self.error = error.localizedDescription
    }

    private func undoLastTransfer() {
        guard !busy, let undoBackup else { return }
        busy = true
        Task { @MainActor in
            defer { finishOperation() }
            do {
                try await Desktop.inspect {
                    try History.restoreCompletedBackup(undoBackup, requireClosed: Desktop.requireClosed)
                }
                self.undoBackup = nil
                status = "רשימת היעד חזרה למצב שלפני המעבר."
            } catch {
                await reportHistoryFailure(error)
            }
        }
    }

    private func pruneBackups() {
        guard !busy else { return }
        busy = true
        Task { @MainActor in
            defer { finishOperation() }
            do {
                let removed = try await Desktop.inspect { try History.pruneOldBackups(keeping: 20) }
                status = removed == 0 ? "אין גיבויים ישנים לניקוי." : "נמחקו \(removed) גיבויים ישנים."
            } catch {
                await reportHistoryFailure(error)
            }
        }
    }
}
