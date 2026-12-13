import SwiftUI

struct SwitchDashboard: View {
    let accounts: [Profile]
    let current: Profile?
    let sourceIsClosed: Bool
    let pending: Set<String>
    @Binding var selection: String
    let profilesLoaded: Bool
    let recoveryPending: Bool
    let busy: Bool
    let status: String?
    let transferProgress: History.Progress?
    let backup: URL?
    let reload: () -> Void
    let recover: () -> Void
    let undo: (() -> Void)?
    let prune: () -> Void
    let add: () -> Void
    let remove: (Profile) -> Void
    let open: (Profile) -> Void
    let signIn: (Profile) -> Void
    let retrySignIn: (Profile) -> Void
    let replace: (Profile) -> Void

    @Environment(\.colorScheme) private var appearance
    private var dark: Bool { appearance == .dark }
    private let accent = Color.accentColor
    private var canvas: Color { Color(nsColor: .windowBackgroundColor) }
    private var card: Color { Color(nsColor: .controlBackgroundColor) }
    private var border: Color { .primary.opacity(dark ? 0.13 : 0.09) }
    private var destination: Profile? { accounts.first { $0.id == selection } }
    private var needsSignIn: Bool { destination.map { pending.contains($0.id) } ?? false }
    private var canTransfer: Bool {
        profilesLoaded && !recoveryPending && !busy && !needsSignIn && current != nil && destination != nil && destination != current
            && !pending.contains(current?.id ?? "")
    }

    var body: some View {
        ScrollView {
            panels
                .padding(.horizontal, 24)
                .padding(.top, 16)
                .padding(.bottom, 16)
        }
        .background(canvas.ignoresSafeArea())
    }

    private var panels: some View {
        HStack(alignment: .top, spacing: 16) {
            accountPanel.frame(maxWidth: .infinity, alignment: .topLeading)
            transferPanel.frame(width: 230)
        }
    }

    private var accountPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("חשבונות").font(.headline)
                Text(accounts.count.formatted())
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(Color.primary.opacity(0.06), in: Capsule())
                    .accessibilityHidden(true)
                Spacer()
                if profilesLoaded, !recoveryPending, let destination {
                    Button(role: .destructive) { remove(destination) } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("הסר חשבון")
                    .help("הסר חשבון מהרשימה")
                    .disabled(busy)
                }
                if profilesLoaded {
                    Button(action: add) { Label("הוסף חשבון", systemImage: "plus") }
                        .buttonStyle(.bordered)
                        .disabled(busy || recoveryPending)
                } else {
                    Button("טען שוב", action: reload)
                        .buttonStyle(.bordered)
                        .disabled(busy)
                }
            }
            accountRows
        }
        .padding(16)
        .background(card, in: RoundedRectangle(cornerRadius: 18))
        .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(border) }
    }

    private var accountRows: some View {
        VStack(spacing: 8) {
            ForEach(accounts) { account in accountRow(account) }
        }
        .padding(1)
    }

    private func accountRow(_ account: Profile) -> some View {
        let selected = account.id == selection
        let isCurrent = account.id == current?.id
        return Button { selection = account.id } label: {
            HStack(spacing: 11) {
                Image(systemName: "person.fill")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(accent)
                    .frame(width: 34, height: 34)
                    .background(accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityHidden(true)
                Text(account.name).font(.callout.weight(.semibold)).lineLimit(1)
                    .help(account.name)
                Spacer(minLength: 3)
                if pending.contains(account.id) {
                    Text("ממתין להתחברות").font(.caption2).foregroundStyle(.secondary).fixedSize()
                }
                if isCurrent {
                    Label(sourceIsClosed ? "חשבון אחרון" : "חשבון נוכחי",
                          systemImage: sourceIsClosed ? "clock" : "circle.fill")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(dark ? Color.mint : Color(red: 0.08, green: 0.37, blue: 0.26))
                        .padding(.horizontal, 7).padding(.vertical, 5)
                        .background(Color.green.opacity(dark ? 0.15 : 0.10), in: Capsule())
                        .fixedSize()
                }
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 16))
                    .foregroundStyle(selected ? accent : Color.secondary.opacity(0.65))
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? accent.opacity(dark ? 0.16 : 0.08) : Color.primary.opacity(0.025),
                        in: RoundedRectangle(cornerRadius: 12))
            .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(selected ? accent.opacity(0.55) : border) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(busy)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var transferPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("פרטי המעבר").font(.headline)
            VStack(alignment: .leading, spacing: 13) {
                transferRow("מקור", value: current?.name ?? "לא זוהה חשבון מקור", icon: "person.crop.circle", color: .secondary)
                Divider()
                transferRow("יעד", value: destination?.name ?? "בחר חשבון", icon: "arrow.left.circle.fill", color: accent)
            }
            .padding(13)
            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))

            Label(transferHint, systemImage: needsSignIn || current == nil ? "info.circle" : "externaldrive.badge.checkmark")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if recoveryPending {
                Button("שחזר מעבר שנקטע", action: recover)
                    .buttonStyle(.borderedProminent)
                    .disabled(busy || !sourceIsClosed)
            } else if needsSignIn, let destination {
                Button {
                    signIn(destination)
                } label: {
                    Text("התחבר עם ‪Google‬").frame(maxWidth: .infinity, minHeight: 23)
                }
                .controlSize(.large)
                .buttonStyle(.borderedProminent)
                .disabled(busy || !profilesLoaded)

                if !sourceIsClosed {
                    Button("נסה לסגור חלונות אחרים") { retrySignIn(destination) }
                        .buttonStyle(.bordered)
                        .disabled(busy || !profilesLoaded)
                }
            } else {
                Button {
                    if let destination { replace(destination) }
                } label: {
                    Label("עבור והחלף שיחות", systemImage: "arrow.left")
                        .font(.callout.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 23)
                }
                .controlSize(.large)
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canTransfer)

                Button {
                    if let destination { open(destination) }
                } label: {
                    Text("פתח חשבון").frame(maxWidth: .infinity, minHeight: 20)
                }
                .buttonStyle(.bordered)
                .disabled(busy || !profilesLoaded || destination == nil)
            }
            if status != nil || transferProgress != nil || backup != nil {
                operationFeedback
            }
        }
        .padding(16)
        .background(card, in: RoundedRectangle(cornerRadius: 18))
        .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(border) }
    }

    private var transferHint: String {
        if recoveryPending {
            return sourceIsClosed ? "יש לשחזר את רשימת היעד לפני פעולה נוספת."
                : "סגור את ‪Claude‬ כדי להשלים את שחזור רשימת היעד."
        }
        if !profilesLoaded { return "רשימת החשבונות אינה זמינה. נסה לטעון אותה שוב." }
        if needsSignIn { return "ההתחברות תושלם בחלון של ‪Claude‬ ובדפדפן." }
        if current == nil {
            return sourceIsClosed ? "פתח את חשבון המקור פעם אחת כדי שהיישום יזכור אותו."
                : "עבור לחלון המקור כדי לזהות את החשבון הנוכחי."
        }
        if sourceIsClosed { return "‪Claude‬ סגור. ההעברה תשתמש בחשבון האחרון ותגבה את רשימת היעד." }
        if let current, pending.contains(current.id) { return "החשבון הנוכחי עדיין ממתין להתחברות." }
        return "רשימת היעד מוחלפת אחרי גיבוי"
    }

    private func transferRow(_ title: String, value: String, icon: String, color: Color) -> some View {
        HStack(spacing: 9) {
            Image(systemName: icon).font(.system(size: 17)).foregroundStyle(color)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.caption2).foregroundStyle(.secondary)
                Text(value).font(.callout.weight(.semibold)).lineLimit(1).help(value)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var operationFeedback: some View {
        VStack(alignment: .leading, spacing: 8) {
            if status != nil || transferProgress != nil {
                HStack(alignment: .top, spacing: 8) {
                    if busy {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "info.circle").foregroundStyle(accent).accessibilityHidden(true)
                    }
                    if let transferProgress {
                        TransferProgressLabel(progress: transferProgress)
                    } else if let status {
                        Text(status)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                }
            }
            if let backup {
                HStack {
                    Button("פתח גיבוי") { Desktop.revealBackup(backup) }
                    Button("נקה גיבויים ישנים", action: prune).disabled(busy || recoveryPending)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            if let undo {
                Button("בטל מעבר אחרון", action: undo)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(busy || recoveryPending)
            }
        }
    }
}

struct TransferProgressLabel: View {
    let progress: History.Progress

    private var phaseLabel: String {
        switch progress.phase {
        case .planning: "בודק רשומות ותמלולים"
        case .backingUp: "יוצר גיבוי ליעד"
        case .copying: "מעתיק תמלולים"
        case .updatingRecords: "מעביר רשומות שיחה"
        case .removing: "מסיר רשומות קודמות מהיעד"
        }
    }

    var body: some View {
        let total = progress.total.formatted()
        let completed = progress.completed.formatted()
        VStack(alignment: .leading, spacing: 3) {
            Text(phaseLabel)
                .lineLimit(1)
            HStack(spacing: 4) {
                Text(total)
                    .hidden()
                    .overlay(alignment: .trailing) { Text(completed) }
                Text("מתוך")
                Text(total)
            }
            .monospacedDigit()
            .lineLimit(1)
            .opacity(progress.total > 0 ? 1 : 0)
            .accessibilityHidden(progress.total == 0)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(progress.total > 0 ? "\(phaseLabel), \(completed) מתוך \(total)" : phaseLabel)
    }
}
