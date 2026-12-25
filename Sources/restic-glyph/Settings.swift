import AppKit
import LocalAuthentication
import SwiftUI

final class SettingsModel: ObservableObject {
    @Published var config = Config.load() { didSet { if config != oldValue { try? config.save() } } }
    @Published var restPassword = ""
    @Published var repoPassword = ""
    @Published var hasRestPassword = Keychain.has(restKey)
    @Published var hasRepoPassword = Keychain.has(repoKey)
    @Published var status: RepoStatus = .unknown
    @Published var message = ""
    @Published var revealed: String?
    @Published var changing = false
    @Published var changeError: String?
    var previewModel: Model?   // set only for screenshots

    init() {}
    /// Sample data for screenshots; nothing is read from or written to disk or the Keychain.
    init(preview: Config, status: RepoStatus) {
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
            let s = refusal == nil ? (next ?? checkRepo)(c) : RepoStatus.unknown
            DispatchQueue.main.async {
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
    case repository, folders, schedule
    var id: String { rawValue }
    var title: String {
        switch self {
        case .repository: return L("Repository", "Repository")
        case .folders: return L("Folders", "Ordner")
        case .schedule: return L("Schedule", "Zeitplan")
        }
    }
    var subtitle: String {
        switch self {
        case .repository: return L("Where your backups are stored, its status and the password that encrypts them.",
                                   "Wo deine Backups liegen, ihr Status und das Passwort, das sie verschlüsselt.")
        case .folders: return L("What gets backed up and what is skipped.", "Was gesichert wird und was nicht.")
        case .schedule: return L("How often backups run and how long they are kept.", "Wie oft gesichert wird und wie lange Stände bleiben.")
        }
    }
    var icon: String {
        switch self {
        case .repository: return "externaldrive"
        case .folders: return "folder"
        case .schedule: return "clock"
        }
    }
}

struct SettingsView: View {
    @ObservedObject var vm: SettingsModel
    @State var page: Page? = .repository

    var body: some View {
        NavigationSplitView {
            List(selection: $page) {
                ForEach(Page.allCases) { p in Label(p.title, systemImage: p.icon).tag(p) }
            }
            .safeAreaInset(edge: .top) { SidebarHeader(vm: vm) }
            .navigationSplitViewColumnWidth(min: 190, ideal: 200, max: 240)
        } detail: {
            let p = page ?? .repository
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(p.title).font(.system(size: 22, weight: .semibold))
                    Text(p.subtitle).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 28).padding(.top, 20).padding(.bottom, 6)
                Group {
                    switch p {
                    case .repository: RepositoryPage(vm: vm)
                    case .folders: FoldersPage(vm: vm)
                    case .schedule: SchedulePage(vm: vm)
                    }
                }
                .formStyle(.grouped)
                .scrollContentBackground(.hidden)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(minWidth: 780, minHeight: 560)
        .toolbarBackground(.hidden, for: .windowToolbar)
    }
}

struct SidebarHeader: View {
    @ObservedObject var vm: SettingsModel
    var body: some View {
        let m = readModel(vm.config)
        HStack(spacing: 10) {
            Image(nsImage: barImage(m, t: 0))
            VStack(alignment: .leading, spacing: 1) {
                Text("restic-glyph").font(.system(size: 13, weight: .semibold))
                Text(m.title).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }
}

// MARK: Repository page: drive card, password, connection

struct RepositoryPage: View {
    @ObservedObject var vm: SettingsModel
    @State private var showRenew = false
    @State private var useOther = false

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
                    DisclosureGroup(L("Enter a different password", "Anderes Passwort eintragen"), isExpanded: $useOther) {
                        SecureField(L("Password", "Passwort"), text: $vm.repoPassword)
                        Text(L("For example after the password was renewed on another Mac. It is only saved if it opens the repository.",
                               "Zum Beispiel, nachdem das Passwort auf einem anderen Mac erneuert wurde. Es wird nur gespeichert, wenn es das Repository öffnet."))
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                } header: { Text(L("Password", "Passwort")) } footer: {
                    Text(L("Showing and renewing ask for Touch ID or your Mac password. Keep a copy in your password manager.",
                           "Anzeigen und Erneuern fragen nach Touch ID oder deinem Mac-Passwort. Bewahre eine Kopie im Passwort-Manager auf."))
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } else {
                Section {
                    HStack {
                        TextField(L("Password", "Passwort"), text: $vm.repoPassword).font(.system(.body, design: .monospaced))
                        Button(L("Generate", "Erzeugen")) { vm.repoPassword = generatePassword() }
                        Button(L("Copy", "Kopieren")) { copyToClipboard(vm.repoPassword) }.disabled(vm.repoPassword.isEmpty)
                    }
                } header: { Text(L("Password", "Passwort")) } footer: {
                    Text(L("New repository: generate one and store it in your password manager before saving. Existing repository: enter its password.",
                           "Neues Repository: eins erzeugen und vor dem Speichern im Passwort-Manager ablegen. Bestehendes Repository: dessen Passwort eintragen."))
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }

            Section {
                TextField(L("Location", "Adresse"), text: $vm.config.repository, prompt: Text(verbatim: "rest:http://nas.local:8000/user/mac"))
                TextField(L("Server user", "Server-Benutzer"), text: $vm.config.restUser, prompt: Text(L("optional", "optional")))
                SecureField(L("Server password", "Server-Passwort"), text: $vm.restPassword,
                            prompt: Text(vm.hasRestPassword ? L("saved – leave empty to keep", "gespeichert – leer lassen zum Behalten") : L("optional", "optional")))
            } header: { Text(L("Connection", "Verbindung")) } footer: {
                Text(L("Any restic repository works. For a rest-server the backup only starts when the server answers, so a home server is simply skipped while you are away.",
                       "Jedes restic-Repository funktioniert. Bei einem rest-server startet das Backup nur, wenn der Server antwortet – ein Heimserver wird unterwegs einfach übersprungen."))
                    .font(.footnote).foregroundStyle(.secondary)
            }

            Section {
                Label {
                    Text(L("Forgot the password? restic cannot reset or recover it – that is what keeps your backups private. Without it the existing backups cannot be read; the only way forward is a new repository at a new location.",
                           "Passwort vergessen? restic kann es weder zurücksetzen noch wiederherstellen – genau das hält deine Backups privat. Ohne Passwort sind die bestehenden Backups nicht lesbar; dann hilft nur ein neues Repository an einer neuen Adresse."))
                        .font(.callout).foregroundStyle(.secondary)
                } icon: { Image(systemName: "info.circle").foregroundStyle(.secondary) }
            }

            Section {
                HStack {
                    if !vm.message.isEmpty { Text(vm.message).font(.callout).foregroundStyle(.secondary).lineLimit(3) }
                    Spacer()
                    Button(L("Save", "Speichern")) { vm.savePasswords() }.keyboardShortcut(.defaultAction)
                }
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
        VStack(alignment: .leading, spacing: 12) {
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
            HStack(alignment: .center, spacing: 10) {
                ZStack(alignment: .bottomTrailing) {
                    Image(systemName: "externaldrive.fill").font(.system(size: 24)).foregroundStyle(.secondary)
                    StatusIcon(status: vm.status).font(.system(size: 11))
                        .background(Circle().fill(Color(nsColor: .controlBackgroundColor)).padding(-1.5))
                        .offset(x: 4, y: 3)
                }
                .frame(width: 34, height: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text(vm.config.isSetUp ? vm.config.target : L("No repository connected", "Kein Repository verbunden"))
                        .font(.system(size: 13, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                    Text(statusText).font(.system(size: 11))
                        .foregroundStyle(isError ? Color(nsColor: glyphRed) : .secondary).lineLimit(2)
                }
            }
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 3) {
                ForEach(rows, id: \.label) { r in
                    GridRow {
                        Text(r.label).foregroundStyle(.secondary)
                        Text(r.value).monospacedDigit().lineLimit(1).truncationMode(.middle)
                    }
                }
            }
            .font(.system(size: 11))
        }
        .padding(.vertical, 8)
    }

    var isError: Bool { if case .error = vm.status { return true }; return false }

    var rows: [Row] {
        var r: [Row] = []
        if case .ok(let n, let last) = vm.status {
            r.append(Row(label: L("Snapshots", "Stände"), value: "\(n)"))
            if let last { r.append(Row(label: L("Latest", "Neuester"), value: ago(Date().timeIntervalSince(last)))) }
        }
        r.append(Row(label: L("Backend", "Backend"), value: backend))
        r.append(Row(label: L("Encryption", "Verschlüsselung"), value: L("AES-256 (restic)", "AES-256 (restic)")))
        if !vm.config.restUser.isEmpty { r.append(Row(label: L("Server user", "Server-Benutzer"), value: vm.config.restUser)) }
        return r
    }

    var backend: String {
        let r = vm.config.repository
        if r.hasPrefix("rest:") { return "REST" }
        if r.hasPrefix("sftp:") { return "SFTP" }
        if r.hasPrefix("s3:") { return "S3" }
        if r.hasPrefix("b2:") { return "B2" }
        if r.hasPrefix("rclone:") { return "rclone" }
        return r.isEmpty ? "–" : L("Local", "Lokal")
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
        case .error: Image(systemName: "xmark.octagon.fill").foregroundStyle(Color(nsColor: glyphRed))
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
                    Label(err, systemImage: "xmark.octagon.fill").foregroundStyle(Color(nsColor: glyphRed)).fixedSize(horizontal: false, vertical: true)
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

// MARK: Folders and schedule

struct FoldersPage: View {
    @ObservedObject var vm: SettingsModel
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
                TextEditor(text: $vm.config.excludes)
                    .font(.system(.body, design: .monospaced)).frame(minHeight: 120)
            } header: { Text(L("Exclude", "Ausschließen")) } footer: {
                Text(L("One restic exclude pattern per line, e.g. node_modules or $HOME/Library/Caches. Folders with a CACHEDIR.TAG are skipped automatically.",
                       "Ein restic-Ausschlussmuster pro Zeile, z. B. node_modules oder $HOME/Library/Caches. Ordner mit CACHEDIR.TAG werden automatisch übersprungen."))
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }
}

struct SchedulePage: View {
    @ObservedObject var vm: SettingsModel
    var body: some View {
        Form {
            Section {
                Stepper(value: $vm.config.minHours, in: 1...168) {
                    LabeledContent(L("Back up at most every", "Höchstens alle"), value: L("\(vm.config.minHours) h", "\(vm.config.minHours) Std"))
                }
            } footer: {
                Text(L("Checked every 2 hours. A backup only starts when the server is reachable and the battery is above 20 %.",
                       "Wird alle 2 Stunden geprüft. Ein Backup startet nur, wenn der Server erreichbar ist und der Akku über 20 % liegt."))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section(L("Keep snapshots", "Stände behalten")) {
                Stepper(value: $vm.config.keepDaily, in: 1...90) { LabeledContent(L("Daily", "Täglich"), value: "\(vm.config.keepDaily)") }
                Stepper(value: $vm.config.keepWeekly, in: 0...104) { LabeledContent(L("Weekly", "Wöchentlich"), value: "\(vm.config.keepWeekly)") }
                Stepper(value: $vm.config.keepMonthly, in: 0...120) { LabeledContent(L("Monthly", "Monatlich"), value: "\(vm.config.keepMonthly)") }
            }
        }
    }
}

final class SettingsWindow {
    private var window: NSWindow?
    func show() {
        if window == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(vm: SettingsModel())))
            w.title = L("restic-glyph Settings", "restic-glyph Einstellungen")
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            w.toolbarStyle = .unified
            // Finder-like: no title bar band or separator, content runs up under the traffic lights
            w.titlebarAppearsTransparent = true
            w.titlebarSeparatorStyle = .none
            w.titleVisibility = .hidden
            w.setContentSize(NSSize(width: 860, height: 640))
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}
