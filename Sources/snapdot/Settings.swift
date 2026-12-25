import AppKit
import LocalAuthentication
import SwiftUI

final class SettingsModel: ObservableObject {
    @Published var config = Config.load() { didSet { if persists && config != oldValue { try? config.save() } } }
    /// false for screenshot models: their sample config must never reach the real settings files
    private var persists = true
    @Published var restPassword = ""
    @Published var repoPassword = ""
    @Published var hasRestPassword = Keychain.has(restKey)
    @Published var hasRepoPassword = Keychain.has(repoKey)
    @Published var status: RepoStatus = .unknown
    // success messages disappear after a few seconds, errors stay
    @Published var message = "" {
        didSet {
            guard message == L("Saved", "Gespeichert") || message == L("Password renewed", "Passwort erneuert") else { return }
            let shown = message
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { if self.message == shown { self.message = "" } }
        }
    }
    @Published var revealed: String?
    @Published var changing = false
    @Published var changeError: String?
    var previewModel: Model?   // set only for screenshots
    // sidebar selection: a page's raw value, or "mirror:<id>" for a mirror
    @Published var selection: String? = Page.repository.rawValue
    var page: Page? { get { selection.flatMap(Page.init(rawValue:)) } set { selection = newValue?.rawValue } }
    @Published var checks = 0        // counts status refreshes, so the address checks run again with them
    @Published var route: String?   // the address the last check used
    var messageTarget = "repo"      // which password field the save message belongs to: "repo" or "rest"

    init() {}
    /// Sample data for screenshots; nothing is written to disk or the Keychain.
    init(preview: Config, status: RepoStatus) {
        persists = false
        config = preview; self.status = status; hasRepoPassword = true; hasRestPassword = true
        previewModel = Model(mode: .idle, fill: 0.9, badge: "7H")
    }

    var backupRunning: Bool { readModel(config).mode == .running }

    /// Saves typed passwords, then optionally runs `next` against the repository.
    /// A repository password only replaces a saved one after restic confirmed it opens the repository,
    /// so a typo or a generated password can never lock you out of an existing backup.
    func savePasswords(then next: ((Config) -> RepoStatus)? = nil) {
        let keychainError = L("Could not write to the Keychain", "Schlüsselbund konnte nicht geschrieben werden")
        message = ""
        messageTarget = repoPassword.isEmpty ? "rest" : "repo"
        if !restPassword.isEmpty {
            guard Keychain.set(restKey, restPassword) else { message = keychainError; return }
            restPassword = ""; hasRestPassword = true
        }
        let c = config, newRepo = repoPassword
        let mustVerify = !newRepo.isEmpty && hasRepoPassword
        if !newRepo.isEmpty && !mustVerify {
            guard Keychain.set(repoKey, newRepo) else { message = keychainError; return }
            repoPassword = ""; hasRepoPassword = true
        }
        guard mustVerify || next != nil else { message = L("Saved", "Gespeichert"); return }

        status = .checking
        DispatchQueue.global().async {
            var refusal: String?
            if mustVerify {
                switch verifyRepoPassword(c, newRepo) {
                case .ok, .missing: if !Keychain.set(repoKey, newRepo) { refusal = keychainError }
                case .error(let e): refusal = e
                default: break
                }
            }
            let route = refusal == nil ? activeRepository(c) : nil
            let s = refusal == nil ? (next ?? checkRepo)(c) : RepoStatus.unknown
            DispatchQueue.main.async {
                self.route = route
                self.checks += 1
                if mustVerify && refusal == nil { self.repoPassword = "" }
                self.message = refusal.map { L("Not saved: ", "Nicht gespeichert: ") + $0 } ?? L("Saved", "Gespeichert")
                self.status = s
            }
        }
    }

    func test() { savePasswords(then: checkRepo) }
    func create() { savePasswords(then: initRepo) }

    /// Touch ID or the Mac password before anything that reveals or replaces the repository key.
    func authenticate(_ reason: String, then: @escaping () -> Void) {
        let ctx = LAContext()
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) else {
            message = err?.localizedDescription ?? L("Identification is not available", "Identifizierung nicht verfügbar"); return
        }
        ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { ok, e in
            DispatchQueue.main.async {
                if ok { then() } else if let e = e as? LAError, e.code != .userCancel, e.code != .appCancel { self.message = e.localizedDescription }
            }
        }
    }

    func reveal() {
        authenticate(L("show the repository password", "das Repository-Passwort anzeigen")) {
            self.revealed = Keychain.get(repoKey)
            DispatchQueue.main.asyncAfter(deadline: .now() + 60) { self.revealed = nil }   // hide again after a minute
        }
    }

    func changePassword(to new: String, done: @escaping (Bool) -> Void) {
        changing = true; changeError = nil
        let c = config
        DispatchQueue.global().async {
            let err = changeRepoPassword(c, to: new)
            DispatchQueue.main.async {
                self.changing = false; self.changeError = err
                if err == nil { self.revealed = nil; self.message = L("Password renewed", "Passwort erneuert"); self.test() }
                done(err == nil)
            }
        }
    }

    func addFolders() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = true
        panel.prompt = L("Add", "Hinzufügen")
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            let p = (url.path as NSString).abbreviatingWithTildeInPath
            if !config.paths.contains(p) { config.paths.append(p) }
        }
    }
}

func copyToClipboard(_ s: String) {
    NSPasteboard.general.clearContents(); NSPasteboard.general.setString(s, forType: .string)
}

// MARK: Window layout: sidebar + page

enum Page: String, CaseIterable, Identifiable {
    case repository, folders, schedule, log, restore
    var id: String { rawValue }
    var title: String {
        switch self {
        case .repository: return L("Repository", "Repository")
        case .folders: return L("Folders", "Ordner")
        case .schedule: return L("Schedule", "Zeitplan")
        case .log: return L("Log", "Protokoll")
        case .restore: return L("Restore", "Wiederherstellen")
        }
    }
    var subtitle: String {
        switch self {
        case .repository: return L("Where your backups are stored, its status and the password that encrypts them.",
                                   "Wo deine Backups liegen, ihr Status und das Passwort, das sie verschlüsselt.")
        case .folders: return L("What gets backed up and what is skipped.", "Was gesichert wird und was nicht.")
        case .schedule: return L("How often backups run and how long they are kept.", "Wie oft gesichert wird und wie lange Stände bleiben.")
        case .log: return L("What happened during backups.", "Was bei den Backups passiert ist.")
        case .restore: return L("Browse your backups and bring files back.", "Backups durchsuchen und Dateien zurückholen.")
        }
    }
    var icon: String {
        switch self {
        case .repository: return "externaldrive"
        case .folders: return "folder"
        case .schedule: return "clock"
        case .log: return "list.bullet.rectangle"
        case .restore: return "clock.arrow.circlepath"
        }
    }
}

struct SettingsView: View {
    @ObservedObject var vm: SettingsModel
    init(vm: SettingsModel, page: Page = .repository) { self.vm = vm; vm.page = page }
    @State private var columns: NavigationSplitViewVisibility = .all

    // Finder layout: sidebar with sections (the repository listed under Locations like a drive),
    // page name as window title, actions in the unified toolbar.
    var body: some View {
        NavigationSplitView(columnVisibility: $columns) {
            List(selection: $vm.selection) {
                Section {
                    HStack {
                        RenamableLabel(name: $vm.config.name, placeholder: vm.config.isSetUp ? driveName : L("Repository", "Repository"), icon: "externaldrive.fill")
                        Spacer()
                        // where Finder shows the eject button: the live LED status
                        TimelineView(.periodic(from: .now, by: 1.0 / 3)) { ctx in
                            Image(nsImage: barImage(vm.previewModel ?? readModel(vm.config), t: ctx.date.timeIntervalSinceReferenceDate))
                        }
                    }
                    .tag(Page.repository.rawValue)
                    ForEach(vm.config.mirrors) { mirror in
                        HStack {
                            RenamableLabel(name: Binding(
                                get: { vm.config.mirrors.first { $0.id == mirror.id }?.name ?? "" },
                                set: { n in if let i = vm.config.mirrors.firstIndex(where: { $0.id == mirror.id }) { vm.config.mirrors[i].name = n } }),
                                placeholder: mirror.displayName, icon: "externaldrive")
                            Spacer()
                            TimelineView(.periodic(from: .now, by: 1.0 / 3)) { ctx in
                                Image(nsImage: barImage(mirrorPanelModel(mirrorState(mirror.id)), t: ctx.date.timeIntervalSinceReferenceDate))
                            }
                        }
                        .tag("mirror:" + mirror.id)
                    }
                } header: {
                    HStack {
                        Text(L("Locations", "Orte"))
                        Spacer()
                        // like the + in section headers elsewhere on the Mac
                        Button { let m = Mirror(); vm.config.mirrors.append(m); vm.selection = "mirror:" + m.id } label: {
                            Image(systemName: "plus")
                        }
                        .buttonStyle(.borderless)
                        .help(L("Add mirror", "Spiegel hinzufügen"))
                    }
                }
                Section(L("Backup", "Backup")) {
                    Label(Page.folders.title, systemImage: Page.folders.icon).tag(Page.folders.rawValue)
                    Label(Page.schedule.title, systemImage: Page.schedule.icon).tag(Page.schedule.rawValue)
                }
                Section(L("History", "Verlauf")) {
                    Label(Page.restore.title, systemImage: Page.restore.icon).tag(Page.restore.rawValue)
                    Label(Page.log.title, systemImage: Page.log.icon).tag(Page.log.rawValue)
                }
            }
            .listStyle(.sidebar)
            .safeAreaInset(edge: .bottom) {
                HStack {
                    Link(destination: projectURL) { Label(L("Snapdot on GitHub", "Snapdot auf GitHub"), systemImage: "arrow.up.right.square") }
                    Spacer()
                    Text("v\(appVersion)").foregroundStyle(.tertiary)
                }
                .font(.system(size: 11)).padding(.horizontal, 14).padding(.vertical, 10)
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 210, max: 260)
        } detail: {
            let p = vm.page ?? .repository
            let mirrorIndex = vm.selection.flatMap { sel in vm.config.mirrors.firstIndex { "mirror:" + $0.id == sel } }
            Group {
                if let i = mirrorIndex { MirrorPage(vm: vm, id: vm.config.mirrors[i].id).id(vm.config.mirrors[i].id) }
                else {
                    switch p {
                    case .repository: RepositoryPage(vm: vm)
                    case .folders: FoldersPage(vm: vm)
                    case .schedule: SchedulePage(vm: vm)
                    case .log: LogPage()
                    case .restore: RestorePage(config: vm.config)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(mirrorIndex.map { vm.config.mirrors[$0].displayName } ?? p.title)
            .toolbar {
                // like Finder: brings a collapsed sidebar back (it can also be dragged closed)
                ToolbarItem(placement: .navigation) {
                    Button { withAnimation { columns = columns == .detailOnly ? .all : .detailOnly } } label: {
                        Label(L("Sidebar", "Seitenleiste"), systemImage: "sidebar.left")
                    }
                    .help(L("Show or hide the sidebar", "Seitenleiste ein- oder ausblenden"))
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    Button { vm.test() } label: { Label(L("Refresh", "Aktualisieren"), systemImage: "arrow.clockwise") }
                        .help(L("Check the repository again", "Repository erneut prüfen"))
                        .disabled(vm.status == .checking || !vm.config.isSetUp)
                    Button { triggerBackup() } label: { Label(L("Back up now", "Jetzt sichern"), systemImage: "externaldrive.badge.plus") }
                        .help(L("Start a backup now", "Jetzt ein Backup starten"))
                        .disabled(!vm.config.isSetUp || vm.backupRunning)
                }
            }
        }
        .frame(minWidth: 780, minHeight: 560)
    }

    /// Short drive-like name: the server host, or the last path component for local repositories.
    var driveName: String {
        let raw = vm.config.repository.hasPrefix("rest:") ? String(vm.config.repository.dropFirst(5)) : vm.config.repository
        if let host = URL(string: raw)?.host { return host }
        return (raw as NSString).lastPathComponent
    }
}

// MARK: Repository page: drive card, password, connection

struct RepositoryPage: View {
    @ObservedObject var vm: SettingsModel
    @State private var showRenew = false

    var body: some View {
        Form {
            Section { DriveCard(vm: vm) }

            if vm.hasRepoPassword {
                Section {
                    if let pw = vm.revealed {
                        HStack {
                            Image(systemName: "key.fill").foregroundStyle(.secondary)
                            Text(pw).font(.system(.body, design: .monospaced)).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Button(L("Copy", "Kopieren")) { copyToClipboard(pw) }
                            Button(L("Hide", "Verbergen")) { vm.revealed = nil }
                        }
                    } else {
                        LabeledContent {
                            Button(L("Show …", "Anzeigen …")) { vm.reveal() }
                        } label: {
                            Label(L("Saved in the Keychain", "Im Schlüsselbund gespeichert"), systemImage: "key.fill")
                        }
                    }
                    LabeledContent {
                        Button(L("Renew …", "Erneuern …")) {
                            vm.authenticate(L("renew the repository password", "das Repository-Passwort erneuern")) { vm.changeError = nil; showRenew = true }
                        }
                        .disabled(!vm.config.isSetUp)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L("Renew password", "Passwort erneuern"))
                            Text(L("restic re-keys the repository; your backups stay as they are.", "restic tauscht den Schlüssel; deine Backups bleiben, wie sie sind."))
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                } header: { PasswordHeader() } footer: {
                    Text(L("Touch ID is asked for both. Keep a copy in your password manager.",
                           "Beides fragt nach Touch ID. Bewahre eine Kopie im Passwort-Manager auf."))
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } else {
                Section {
                    HStack {
                        PasswordField(label: L("Password", "Passwort"), text: $vm.repoPassword, prompt: "", secure: false, onSave: { vm.savePasswords() })
                        Button(L("Generate", "Erzeugen")) { vm.repoPassword = generatePassword() }
                        Button(L("Copy", "Kopieren")) { copyToClipboard(vm.repoPassword) }.disabled(vm.repoPassword.isEmpty)
                    }
                    if vm.messageTarget == "repo" { SaveMessage(text: vm.message) }
                } header: { PasswordHeader() } footer: {
                    Text(L("New repository: generate one and keep a copy. Existing one: enter its password.",
                           "Neues Repository: eins erzeugen und eine Kopie aufbewahren. Bestehendes: dessen Passwort eintragen."))
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }

            Section {
                AddressRow(label: L("Address", "Adresse"), repo: $vm.config.repository,
                           prompt: "rest:http://nas.local:8000/user/mac", onRemove: nil,
                           active: !vm.config.alternates.isEmpty && vm.route == vm.config.repository, refresh: vm.checks)
                ForEach(vm.config.alternates.indices, id: \.self) { i in
                    AddressRow(label: L("Then try", "Dann versuchen"), repo: Binding(
                        get: { vm.config.alternates.indices.contains(i) ? vm.config.alternates[i] : "" },
                        set: { if vm.config.alternates.indices.contains(i) { vm.config.alternates[i] = $0 } }),
                               prompt: "rest:https://backup.example.com/user/mac",
                               onRemove: { vm.config.alternates.remove(at: i) }, primary: vm.config.repository,
                               active: vm.config.alternates.indices.contains(i) && vm.route == vm.config.alternates[i], refresh: vm.checks)
                }
                Button(L("Add another address …", "Weitere Adresse hinzufügen …")) { vm.config.alternates.append("") }
                TextField(L("Server user", "Server-Benutzer"), text: $vm.config.restUser, prompt: Text(L("optional", "optional")))
                PasswordField(label: L("Server password", "Server-Passwort"), text: $vm.restPassword,
                              prompt: vm.hasRestPassword ? L("saved – type to replace", "gespeichert – zum Ersetzen eintippen") : L("optional", "optional"),
                              onSave: { vm.savePasswords() })
                if vm.messageTarget == "rest" { SaveMessage(text: vm.message) }
            } header: { Text(L("Connection", "Verbindung")) } footer: {
                Text(L("Tried in order – the first that answers is used. All must point to the same repository.",
                       "Der Reihe nach probiert – die erste, die antwortet, wird genutzt. Alle müssen auf dasselbe Repository zeigen."))
                    .font(.footnote).foregroundStyle(.secondary)
            }


        }
        .sheet(isPresented: $showRenew) { RenewPasswordSheet(vm: vm) }
        .onAppear { if vm.status == .unknown && vm.config.isSetUp && vm.hasRepoPassword { vm.test() } }
    }
}

/// The repository shown like an attached drive, in the same visual language as the menu:
/// live LED panel, title + grey subtitle, two-column table with monospaced digits.
struct DriveCard: View {
    @ObservedObject var vm: SettingsModel
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .top) {
                // same LED panel as in the menu, animated at the same 3 fps
                TimelineView(.periodic(from: .now, by: 1.0 / 3)) { ctx in
                    Image(nsImage: panelImage(vm.previewModel ?? readModel(vm.config), t: ctx.date.timeIntervalSinceReferenceDate))
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 6) {
                    Button { vm.test() } label: { Label(L("Refresh", "Aktualisieren"), systemImage: "arrow.clockwise") }
                        .disabled(vm.status == .checking || !vm.config.isSetUp)
                    if vm.status == .missing {
                        Button(L("Create repository", "Repository anlegen")) { vm.create() }.disabled(!vm.hasRepoPassword)
                    }
                }
            }
            // the server is named in the sidebar; here only the connection status
            Text(statusText).font(.system(size: 12))
                .foregroundStyle(isError ? Color(nsColor: ledRed) : .secondary).lineLimit(2)
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 4) {
                ForEach(rows, id: \.label) { r in
                    GridRow {
                        Text(r.label).foregroundStyle(.secondary)
                        Text(r.value).monospacedDigit().lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(r.tint.map { Color(nsColor: $0) } ?? .primary)
                    }
                }
            }
            .font(.system(size: 11))
        }
        .padding(.vertical, 12)
    }

    var isError: Bool { if case .error = vm.status { return true }; return false }

    var rows: [Row] {
        // snapshots and latest backup are already in the status line above
        var r: [Row] = []
        if let route = vm.route { r.append(Row(label: L("Via", "Über"), value: routeText(route), tint: routeColor(route))) }
        if !vm.config.restUser.isEmpty { r.append(Row(label: L("Server user", "Server-Benutzer"), value: vm.config.restUser)) }
        return r
    }

    var statusText: String {
        switch vm.status {
        case .unknown: return vm.config.isSetUp ? L("Not checked yet", "Noch nicht geprüft") : L("Enter a location below", "Unten eine Adresse eintragen")
        case .checking: return L("Connecting …", "Verbinde …")
        case .missing: return L("Reachable, but there is no repository yet", "Erreichbar, aber dort gibt es noch kein Repository")
        case .error(let e): return e
        case .ok(let n, let last):
            let l = last.map { " · " + L("latest", "neuester") + " " + ago(Date().timeIntervalSince($0)) } ?? ""
            return L("Connected · \(n) snapshots", "Verbunden · \(n) Stände") + l
        }
    }
}

struct StatusIcon: View {
    let status: RepoStatus
    var body: some View {
        switch status {
        case .checking: ProgressView().controlSize(.small)
        case .ok: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .missing: Image(systemName: "questionmark.circle.fill").foregroundStyle(.orange)
        case .error: Image(systemName: "xmark.octagon.fill").foregroundStyle(Color(nsColor: ledRed))
        case .unknown: Image(systemName: "circle.dashed").foregroundStyle(.secondary)
        }
    }
}

/// Renewing: choose or generate the new password, restic re-keys the repository, then the new password is shown.
struct RenewPasswordSheet: View {
    @ObservedObject var vm: SettingsModel
    @Environment(\.dismiss) private var dismiss
    @State private var newPassword = generatePassword()
    @State private var renewed: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let pw = renewed {
                Label(L("Password renewed", "Passwort erneuert"), systemImage: "checkmark.seal.fill")
                    .font(.title3.weight(.semibold)).foregroundStyle(.green)
                Text(L("This is the new repository password. It is saved in the Keychain – store a copy in your password manager now. The old password no longer works.",
                       "Das ist das neue Repository-Passwort. Es ist im Schlüsselbund gespeichert – lege jetzt eine Kopie im Passwort-Manager ab. Das alte Passwort funktioniert nicht mehr."))
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Text(pw).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                        .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.12)))
                    Button(L("Copy", "Kopieren")) { copyToClipboard(pw) }
                }
                HStack { Spacer(); Button(L("Done", "Fertig")) { dismiss() }.keyboardShortcut(.defaultAction) }
            } else {
                Text(L("Renew repository password", "Repository-Passwort erneuern")).font(.title3.weight(.semibold))
                Text(L("restic re-encrypts the repository key with a new password. Your backups stay as they are; the old password stops working.",
                       "restic verschlüsselt den Repository-Schlüssel mit einem neuen Passwort. Deine Backups bleiben, wie sie sind; das alte Passwort funktioniert danach nicht mehr."))
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                DisclosureGroup(L("Already changed on another Mac?", "Schon auf einem anderen Mac geändert?")) {
                    PasswordField(label: L("Current password", "Aktuelles Passwort"), text: $vm.repoPassword, prompt: "",
                                  onSave: { vm.savePasswords() })
                    if vm.messageTarget == "repo" { SaveMessage(text: vm.message) }
                    Text(L("Enter the password that is now in use. It is only saved if it opens the repository.",
                           "Trag das Passwort ein, das jetzt gilt. Es wird nur gespeichert, wenn es das Repository öffnet."))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                HStack {
                    TextField(L("New password", "Neues Passwort"), text: $newPassword).font(.system(.body, design: .monospaced)).textFieldStyle(.roundedBorder)
                    Button(L("Generate", "Erzeugen")) { newPassword = generatePassword() }
                }
                if newPassword.count < 12 {
                    Text(L("Use at least 12 characters.", "Mindestens 12 Zeichen.")).font(.footnote).foregroundStyle(.orange)
                }
                if vm.backupRunning {
                    Label(L("Wait until the running backup has finished.", "Warte, bis das laufende Backup fertig ist."), systemImage: "hourglass").foregroundStyle(.orange)
                }
                if let err = vm.changeError {
                    Label(err, systemImage: "xmark.octagon.fill").foregroundStyle(Color(nsColor: ledRed)).fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    if vm.changing { ProgressView().controlSize(.small); Text(L("Renewing …", "Wird erneuert …")).foregroundStyle(.secondary) }
                    Spacer()
                    Button(L("Cancel", "Abbrechen")) { dismiss() }.keyboardShortcut(.cancelAction).disabled(vm.changing)
                    Button(L("Renew", "Erneuern")) {
                        let pw = newPassword
                        vm.changePassword(to: pw) { ok in if ok { renewed = pw } }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(newPassword.count < 12 || vm.changing || vm.backupRunning)
                }
            }
        }
        .padding(22).frame(width: 500)
        .interactiveDismissDisabled(vm.changing)
    }
}

// MARK: Log

extension LogLevel {
    var symbol: String {
        switch self {
        case .info: return "circle.fill"
        case .success: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.octagon.fill"
        }
    }
    var color: Color {
        switch self {
        case .info: return .secondary
        case .success: return .green
        case .warning: return .orange
        case .error: return Color(nsColor: ledRed)
        }
    }
}

private let timeFormat: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f }()

func dayLabel(_ d: Date) -> String {
    if Calendar.current.isDateInToday(d) { return L("Today", "Heute") }
    if Calendar.current.isDateInYesterday(d) { return L("Yesterday", "Gestern") }
    return d.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
}

struct LogPage: View {
    enum Filter: Hashable { case all, warnings, errors }
    struct Shown: Identifiable { var run: LogRun; var entries: [LogEntry]; var id: Int { run.id } }
    struct Group: Identifiable { var entries: [LogEntry]; var id: Int { entries[0].id } }

    @State private var runs: [LogRun] = []
    @State private var query = ""
    @State private var filter = Filter.all
    @State private var loadedAt = 0.0

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Picker("", selection: $filter) {
                    Text(L("All", "Alle")).tag(Filter.all)
                    Text(L("Warnings", "Warnungen")).tag(Filter.warnings)
                    Text(L("Errors", "Fehler")).tag(Filter.errors)
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 270)
                Spacer()
                HStack(spacing: 6) {
                    Image(systemName: "line.3.horizontal.decrease").foregroundStyle(.secondary)
                    TextField(L("Filter log", "Protokoll filtern"), text: $query).textFieldStyle(.plain)
                    if !query.isEmpty { Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.borderless).foregroundStyle(.secondary) }
                }
                .padding(.horizontal, 8).padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.secondary.opacity(0.12)))
                .frame(width: 240)
                Button { runDetached("/usr/bin/open", ["-a", "Console", logPath]) } label: { Image(systemName: "doc.plaintext") }
                    .buttonStyle(.borderless).help(L("Open the raw log file", "Rohe Protokolldatei öffnen"))
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            Divider()
            let shown = visible
            if shown.isEmpty {
                ContentUnavailableView(runs.isEmpty ? L("No log yet", "Noch kein Protokoll") : L("Nothing matches", "Keine Treffer"),
                                       systemImage: "list.bullet.rectangle",
                                       description: Text(runs.isEmpty ? L("Entries appear after the first backup run.", "Einträge erscheinen nach dem ersten Backup.")
                                                                      : L("Try another filter or search term.", "Anderen Filter oder Suchbegriff probieren.")))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(shown) { s in
                        Section { ForEach(groups(s.entries)) { GroupRow(group: $0) } } header: { RunHeader(run: s.run) }
                    }
                }
                .listStyle(.inset)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)   // keeps the layout when nothing matches
        // reparse only when the file changed; cheap enough to poll while the page is open
        .task { while !Task.isCancelled { reload(); try? await Task.sleep(for: .seconds(3)) } }
    }

    func reload() {
        let m = mtime(logPath) ?? 0
        guard m != loadedAt else { return }
        loadedAt = m
        runs = parseLog(read(logPath))
    }

    var visible: [Shown] {
        runs.compactMap { r in
            let e = r.entries.filter(matches)
            return e.isEmpty ? nil : Shown(run: r, entries: e)
        }
    }

    func matches(_ e: LogEntry) -> Bool {
        switch filter {
        case .warnings where e.level < .warning: return false
        case .errors where e.level != .error: return false
        default: break
        }
        guard !query.isEmpty else { return true }
        return [e.title, e.detail, e.item ?? ""].contains { $0.localizedCaseInsensitiveContains(query) }
    }

    /// Identical file errors (3 or more) collapse into one expandable row.
    func groups(_ entries: [LogEntry]) -> [Group] {
        let counts = Dictionary(grouping: entries.filter { $0.item != nil }, by: \.title).mapValues(\.count)
        var out: [Group] = [], index: [String: Int] = [:]
        for e in entries {
            if e.item != nil, (counts[e.title] ?? 0) >= 3 {
                if let i = index[e.title] { out[i].entries.append(e) } else { index[e.title] = out.count; out.append(Group(entries: [e])) }
            } else { out.append(Group(entries: [e])) }
        }
        return out
    }
}

struct RunHeader: View {
    let run: LogRun
    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(run.result.color).frame(width: 7, height: 7)
            Text(run.title).fontWeight(.semibold).foregroundStyle(.primary)
            if let s = run.start {
                Text("\(dayLabel(s)) · \(timeFormat.string(from: s))").monospacedDigit().foregroundStyle(.secondary)
            }
            Spacer()
            if run.isBackup, let s = run.start, let e = run.end, e > s {
                Text(duration(e.timeIntervalSince(s))).monospacedDigit().foregroundStyle(.secondary)
            }
        }
        .font(.system(size: 12))
        .textCase(nil)
    }
}

struct GroupRow: View {
    let group: LogPage.Group
    var body: some View {
        if group.entries.count == 1 {
            EntryRow(entry: group.entries[0])
        } else {
            DisclosureGroup {
                ForEach(group.entries) { EntryRow(entry: $0, showTitle: false) }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    TimeCode(date: group.entries[0].date)
                    Image(systemName: group.entries[0].level.symbol).foregroundStyle(group.entries[0].level.color).font(.system(size: 11))
                    Text("\(group.entries.count) × ").monospacedDigit().fontWeight(.semibold) + Text(group.entries[0].title).fontWeight(.medium)
                    Text(group.entries[0].detail).foregroundStyle(.secondary).lineLimit(1)
                }
                .font(.system(size: 12))
            }
        }
    }
}

struct TimeCode: View {
    let date: Date?
    var body: some View {
        Text(date.map { timeFormat.string(from: $0) } ?? "––:––:––")
            .font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
            .help(date.map { $0.formatted(date: .complete, time: .standard) } ?? "")
    }
}

struct EntryRow: View {
    let entry: LogEntry
    var showTitle = true
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            TimeCode(date: entry.date)
            Image(systemName: entry.level.symbol).foregroundStyle(entry.level.color)
                .font(.system(size: entry.level == .info ? 6 : 11))
                .frame(width: 12)
            VStack(alignment: .leading, spacing: 2) {
                if showTitle { Text(entry.title).fontWeight(entry.level >= .warning ? .medium : .regular).textSelection(.enabled) }
                if let item = entry.item {
                    Text(item.replacingOccurrences(of: home, with: "~")).foregroundStyle(showTitle ? .secondary : .primary)
                        .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                }
                if !entry.detail.isEmpty && (showTitle || entry.item == nil) {
                    if entry.detail.contains("\n") {
                        // tool output (tables): collapsed, monospaced, scrolls sideways instead of wrapping
                        DisclosureGroup(L("Details", "Details")) {
                            ScrollView(.horizontal) {
                                Text(entry.detail).font(.system(size: 10.5, design: .monospaced)).fixedSize().textSelection(.enabled)
                            }
                        }
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                    } else {
                        Text(entry.detail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2).textSelection(.enabled)
                    }
                }
            }
            .font(.system(size: 12))
        }
        .padding(.vertical, 1)
        .contextMenu {
            Button(L("Copy line", "Zeile kopieren")) { copyToClipboard(entry.raw) }
            if let item = entry.item {
                Button(L("Copy path", "Pfad kopieren")) { copyToClipboard(item) }
                Button(L("Show in Finder", "Im Finder zeigen")) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item)]) }
            }
        }
    }
}

// MARK: Folders and schedule

struct FoldersPage: View {
    @ObservedObject var vm: SettingsModel

    /// One exclude set as a switch; hovering shows its exact patterns.
    func setToggle(_ set: ExcludeSet) -> some View {
        Toggle(isOn: Binding(
            get: { vm.config.excludeSetIDs.contains(set.id) },
            set: { on in
                vm.config.excludeSetIDs.removeAll { $0 == set.id }
                if on { vm.config.excludeSetIDs.append(set.id) }
            })) {
            VStack(alignment: .leading, spacing: 2) {
                Text(set.title)
                Text(set.detail).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .help(set.patterns.joined(separator: "\n"))
    }

    var body: some View {
        Form {
            Section(L("Folders to back up", "Zu sichernde Ordner")) {
                if vm.config.paths.isEmpty { Text(L("No folders yet", "Noch keine Ordner")).foregroundStyle(.secondary) }
                ForEach(vm.config.paths, id: \.self) { p in
                    HStack {
                        let exists = FileManager.default.fileExists(atPath: (p as NSString).expandingTildeInPath)
                        Image(systemName: exists ? "folder.fill" : "exclamationmark.triangle.fill").foregroundStyle(exists ? Color.accentColor : .orange)
                        Text(p).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button { vm.config.paths.removeAll { $0 == p } } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless).help(L("Remove", "Entfernen"))
                    }
                }
                Button(L("Add folders …", "Ordner hinzufügen …")) { vm.addFolders() }
            }
            Section {
                Toggle(L("Automatically download iCloud files", "iCloud-Dateien automatisch herunterladen"), isOn: $vm.config.icloudDownload)
            } footer: {
                Text(L("Files that live only in iCloud are downloaded before each backup, so they can be read.",
                       "Dateien, die nur in iCloud liegen, werden vor jedem Backup geladen, damit sie lesbar sind."))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section {
                Toggle(isOn: $vm.config.autoExclude) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("What apps mark as not needed", "Was Apps als unnötig markieren"))
                        Text(L("Caches and downloads that apps flag for Time Machine – detected once a day", "Caches und Downloads, die Apps für Time Machine kennzeichnen – einmal am Tag erkannt"))
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                ForEach(excludeSets.filter { $0.group != .media }) { setToggle($0) }
            } header: { Text(L("Skip automatically", "Automatisch überspringen")) } footer: {
                Text(L("Things that can be recreated and only take up space. Folders with a CACHEDIR.TAG (e.g. Rust's target) are always skipped.",
                       "Dinge, die sich neu erzeugen lassen und nur Platz kosten. Ordner mit CACHEDIR.TAG (z. B. target bei Rust) werden immer übersprungen."))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section {
                ForEach(excludeSets.filter { $0.group == .media }) { setToggle($0) }
            } header: { Text(L("Media apps", "Medien-Apps")) } footer: {
                Text(L("Caches the apps rebuild on their own. Hover a switch to see what is skipped.",
                       "Caches, die die Apps selbst neu erzeugen. Mit der Maus über einem Schalter siehst du, was übersprungen wird."))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section {
                TextEditor(text: $vm.config.excludes)
                    .font(.system(.body, design: .monospaced)).frame(minHeight: 90)
            } header: { Text(L("Your own patterns", "Eigene Muster")) } footer: {
                Text(L("One restic pattern per line, e.g. $HOME/Movies/Renders or *.tmp. Lines starting with # are comments.",
                       "Ein restic-Muster pro Zeile, z. B. $HOME/Movies/Renders oder *.tmp. Zeilen mit # am Anfang sind Kommentare."))
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }
}

struct SchedulePage: View {
    @ObservedObject var vm: SettingsModel
    @State private var custom = false

    /// Minimum hours between backups. Slightly under the nominal interval, so a backup
    /// a little early the next day still counts (the runner checks every 30 minutes).
    static let presets: [(hours: Int, title: String)] = [
        (1, L("Every hour", "Stündlich")),
        (4, L("Every 4 hours", "Alle 4 Stunden")),
        (10, L("Twice a day", "Zweimal am Tag")),
        (20, L("Once a day", "Einmal am Tag")),
        (160, L("Once a week", "Einmal pro Woche")),
    ]

    /// How long the history reaches back, as restic forget's keep-daily / keep-weekly / keep-monthly.
    static let retention: [(title: String, keep: (Int, Int, Int))] = [
        (L("1 week", "1 Woche"), (7, 0, 0)),
        (L("1 month", "1 Monat"), (7, 4, 0)),
        (L("3 months", "3 Monate"), (7, 4, 3)),
        (L("1 year", "1 Jahr"), (7, 4, 12)),
        (L("2 years", "2 Jahre"), (7, 4, 24)),
    ]

    var body: some View {
        let h = vm.config.minHours
        Form {
            Section {
                Picker(L("Back up", "Sichern"), selection: Binding(
                    get: { custom ? 0 : h },
                    set: { if $0 == 0 { custom = true } else { custom = false; vm.config.minHours = $0 } })) {
                    ForEach(Self.presets, id: \.hours) { Text($0.title).tag($0.hours) }
                    Divider()
                    Text(L("Custom …", "Eigene …")).tag(0)
                }
                if custom {
                    Stepper(value: $vm.config.minHours, in: 1...168) {
                        LabeledContent(L("At most every", "Höchstens alle"), value: L("\(h) h", "\(h) Std"))
                    }
                }
                Toggle(L("Also on battery (above 20 %)", "Auch im Akkubetrieb (über 20 %)"), isOn: $vm.config.onBattery)
                LabeledContent(L("Next backup", "Nächstes Backup"),
                               value: nextBackupText(last: mtime(stateDir + "/last-backup"), minHours: h, running: vm.backupRunning))
            } header: { Text(L("Backups", "Backups")) } footer: {
                Text(L("Checked every 30 minutes; starts only when the server is reachable.",
                       "Wird alle 30 Minuten geprüft; startet nur, wenn der Server erreichbar ist."))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section {
                Picker(L("Keep backups for", "Backups aufbewahren"), selection: Binding(
                    get: { Self.retention.firstIndex { $0.keep == (vm.config.keepDaily, vm.config.keepWeekly, vm.config.keepMonthly) } ?? -1 },
                    set: { i in
                        guard Self.retention.indices.contains(i) else { return }
                        (vm.config.keepDaily, vm.config.keepWeekly, vm.config.keepMonthly) = Self.retention[i].keep
                    })) {
                    ForEach(Self.retention.indices, id: \.self) { Text(Self.retention[$0].title).tag($0) }
                    // settings edited by hand that match no choice stay as they are
                    if !Self.retention.contains(where: { $0.keep == (vm.config.keepDaily, vm.config.keepWeekly, vm.config.keepMonthly) }) {
                        Text(L("Custom", "Eigene")).tag(-1)
                    }
                }
            } header: { Text(L("History", "Verlauf")) } footer: {
                Text(L("Recent backups are kept in full, older ones are thinned out: one per day for the last week, then one per week, then one per month. More history needs more space on the server.",
                       "Neue Backups bleiben vollständig, ältere werden ausgedünnt: eines pro Tag für die letzte Woche, danach eines pro Woche, danach eines pro Monat. Mehr Verlauf braucht mehr Platz auf dem Server."))
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .onAppear { custom = !Self.presets.contains { $0.hours == vm.config.minHours } }
    }
}

final class SettingsWindow {
    private var window: NSWindow?
    private let vm = SettingsModel()
    func show(page: Page? = nil) {
        if let page { vm.page = page }
        if window == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(vm: vm, page: vm.page ?? .repository)))
            w.title = L("Snapdot Settings", "Snapdot Einstellungen")
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            w.toolbarStyle = .unified   // Finder: title and toolbar in one row
            w.setContentSize(NSSize(width: 860, height: 640))
            w.isReleasedWhenClosed = false
            w.center()
            window = w
            // a click anywhere that is not a text field ends editing, like in Finder or System Settings
            NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { e in
                if e.window === w, let content = w.contentView,
                   let hit = content.hitTest(content.convert(e.locationInWindow, from: nil)),
                   !(hit is NSTextField || hit is NSTextView) {
                    w.makeFirstResponder(nil)
                }
                return e
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

/// One repository address with its route label (LAN, Tailscale, Internet) and a warning for
/// unencrypted internet addresses, where the server login would travel in plain text.
struct AddressRow: View {
    let label: String
    @Binding var repo: String
    let prompt: String
    let onRemove: (() -> Void)?
    var primary: String? = nil   // set for further addresses: they must reach the same repository path
    var active = false           // this is the address Snapdot uses right now
    var refresh = 0              // changes when the status was refreshed: check again
    @State private var answers: Bool?
    @FocusState private var focused: Bool

    var body: some View {
        let trimmed = repo.trimmingCharacters(in: .whitespaces)
        let insecure = trimmed.hasPrefix("rest:http://") && routeLabel(trimmed) == L("Internet", "Internet")
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                TextField(label, text: $repo, prompt: Text(verbatim: prompt))
                    .focused($focused)
                    // a pasted address is complete: end editing so it is checked right away
                    .onChange(of: repo) { old, new in if new.count - old.count > 3 { focused = false } }
                if !trimmed.isEmpty {
                    Text(routeLabel(trimmed)).font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(Color(nsColor: routeColor(trimmed)).opacity(0.18)))
                        .foregroundStyle(Color(nsColor: routeColor(trimmed)))
                    if active {
                        Text(L("in use", "aktiv")).font(.system(size: 10, weight: .semibold))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Capsule().fill(Color.green.opacity(0.18))).foregroundStyle(.green)
                    }
                    Group {
                        if let ok = answers {
                            Image(systemName: ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .foregroundStyle(ok ? Color.green : Color(nsColor: ledRed))
                                .help(ok ? L("Answers", "Antwortet") : L("Does not answer right now", "Antwortet gerade nicht"))
                        } else {
                            ProgressView().controlSize(.mini).help(L("Checking …", "Prüfe …"))
                        }
                    }
                    .frame(width: 16)
                }
                if let onRemove {
                    Button(action: onRemove) { Image(systemName: "minus.circle") }.buttonStyle(.borderless).help(L("Remove", "Entfernen"))
                }
            }
            if let primary, let mine = repoPath(trimmed), let main = repoPath(primary), mine != main {
                Label(L("Path differs from the first address (\(main)) – all addresses must point to the same repository.",
                        "Pfad weicht von der ersten Adresse ab (\(main)) – alle Adressen müssen auf dasselbe Repository zeigen."),
                      systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundStyle(.orange)
            }
            if insecure {
                Label(L("Over the internet, use https – with http the server password travels unencrypted.",
                        "Übers Internet https nutzen – mit http geht das Server-Passwort unverschlüsselt durchs Netz."),
                      systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundStyle(.orange)
            }
        }
        // checked when the page opens and shortly after the address was edited
        .task(id: "\(trimmed)#\(refresh)") {
            answers = nil
            guard !trimmed.isEmpty else { return }
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            let ok = await Task.detached { reachable(trimmed) }.value
            if !Task.isCancelled { answers = ok }
        }
    }
}

/// A password field with Discard / Save right next to it, shown as soon as something was typed.
struct PasswordField: View {
    let label: String
    @Binding var text: String
    let prompt: String
    var secure = true
    let onSave: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        HStack {
            Group {
                if secure { SecureField(label, text: $text, prompt: Text(prompt)) }
                else { TextField(label, text: $text, prompt: Text(prompt)).font(.system(.body, design: .monospaced)) }
            }
            .focused($focused)
            // shown while editing; Save only becomes active once something was typed
            if focused || !text.isEmpty {
                Button(L("Discard", "Verwerfen")) { text = ""; focused = false; NSApp.keyWindow?.makeFirstResponder(nil) }
                Button(L("Save", "Speichern")) { focused = false; NSApp.keyWindow?.makeFirstResponder(nil); onSave() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(text.isEmpty)
            }
        }
    }
}

/// Result of the last password save, shown under the field it belongs to; success fades on its own.
struct SaveMessage: View {
    let text: String
    var body: some View {
        if text == L("Saved", "Gespeichert") || text == L("Password renewed", "Passwort erneuert") {
            Label(text, systemImage: "checkmark.circle.fill").font(.callout).foregroundStyle(.green)
        } else if !text.isEmpty {
            Label(text, systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// "Password" section header with an info icon that explains what happens if it is forgotten.
struct PasswordHeader: View {
    var body: some View {
        HStack(spacing: 4) {
            Text(L("Password", "Passwort"))
            Image(systemName: "info.circle").foregroundStyle(.secondary)
                .help(L("Forgot it? restic cannot reset or recover it – that keeps your backups private. Without it the existing backups cannot be read.",
                        "Vergessen? restic kann es weder zurücksetzen noch wiederherstellen – das hält deine Backups privat. Ohne Passwort sind die bestehenden Backups nicht lesbar."))
        }
    }
}
