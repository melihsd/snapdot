import AppKit
import SwiftUI

final class SettingsModel: ObservableObject {
    @Published var config = Config.load() { didSet { if config != oldValue { try? config.save() } } }
    @Published var restPassword = ""
    @Published var repoPassword = ""
    @Published var hasRestPassword = Keychain.has(restKey)
    @Published var hasRepoPassword = Keychain.has(repoKey)
    @Published var status: RepoStatus = .unknown
    @Published var message = ""

    /// Saves typed passwords, then optionally runs `next` against the repository.
    /// A repository password only replaces a saved one after restic confirmed it opens the repository,
    /// so a typo or a freshly generated password can never lock you out of an existing backup.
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

    func generateRepoPassword() {
        var bytes = [UInt8](repeating: 0, count: 24)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        repoPassword = Data(bytes).base64EncodedString()
    }

    func test() { savePasswords(then: checkRepo) }
    func create() { savePasswords(then: initRepo) }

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

struct SettingsView: View {
    @ObservedObject var vm: SettingsModel
    var body: some View {
        TabView {
            AccountTab(vm: vm).tabItem { Label(L("Account", "Konto"), systemImage: "person.crop.circle") }
            FoldersTab(vm: vm).tabItem { Label(L("Folders", "Ordner"), systemImage: "folder") }
            ScheduleTab(vm: vm).tabItem { Label(L("Schedule", "Zeitplan"), systemImage: "clock") }
        }
        .frame(width: 540, height: 460)
    }
}

struct AccountTab: View {
    @ObservedObject var vm: SettingsModel
    var body: some View {
        Form {
            Section(L("Repository", "Repository")) {
                TextField(L("Location", "Adresse"), text: $vm.config.repository, prompt: Text(verbatim: "rest:http://nas.local:8000/user/mac"))
                TextField(L("Server user (REST)", "Server-Benutzer (REST)"), text: $vm.config.restUser, prompt: Text(L("optional", "optional")))
                SecureField(L("Server password", "Server-Passwort"), text: $vm.restPassword,
                            prompt: Text(vm.hasRestPassword ? L("saved – leave empty to keep", "gespeichert – leer lassen zum Behalten") : L("optional", "optional")))
                HStack {
                    SecureField(L("Repository password", "Repository-Passwort"), text: $vm.repoPassword,
                                prompt: Text(vm.hasRepoPassword ? L("saved – leave empty to keep", "gespeichert – leer lassen zum Behalten") : L("required", "erforderlich")))
                    // only for a new setup: a generated password cannot open an existing repository
                    if !vm.hasRepoPassword {
                        Button(L("Generate", "Erzeugen")) { vm.generateRepoPassword() }
                            .help(L("Creates a random password for a new repository. Copy it to your password manager before saving.",
                                    "Erzeugt ein zufälliges Passwort für ein neues Repository. Vor dem Speichern in den Passwort-Manager kopieren."))
                    }
                }
                if vm.hasRepoPassword {
                    Text(L("A new password is only saved if it opens the repository. To change the repository's password, run `restic key passwd` first.",
                           "Ein neues Passwort wird nur gespeichert, wenn es das Repository öffnet. Um das Passwort des Repositorys zu ändern, zuerst `restic key passwd` ausführen."))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if !vm.repoPassword.isEmpty && !vm.hasRepoPassword {
                    Text(vm.repoPassword).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
                }
            }
            Section(L("Status", "Status")) {
                HStack(spacing: 8) {
                    statusIcon
                    Text(statusText).lineLimit(2)
                    Spacer()
                    if vm.status == .missing { Button(L("Create repository", "Repository anlegen")) { vm.create() } }
                    Button(L("Test connection", "Verbindung testen")) { vm.test() }.disabled(vm.status == .checking)
                }
            }
            Section {
                HStack {
                    Text(L("Passwords are stored in the macOS Keychain. Keep the repository password somewhere safe – without it the backup cannot be restored.",
                           "Passwörter liegen im macOS-Schlüsselbund. Bewahre das Repository-Passwort zusätzlich sicher auf – ohne es lässt sich das Backup nicht wiederherstellen."))
                        .font(.footnote).foregroundStyle(.secondary)
                    Spacer()
                    if !vm.message.isEmpty { Text(vm.message).font(.footnote).foregroundStyle(.secondary).lineLimit(3) }
                    Button(L("Save", "Speichern")) { vm.savePasswords() }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder var statusIcon: some View {
        switch vm.status {
        case .checking: ProgressView().controlSize(.small)
        case .ok: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .missing: Image(systemName: "questionmark.circle.fill").foregroundStyle(.orange)
        case .error: Image(systemName: "xmark.octagon.fill").foregroundStyle(Color(nsColor: glyphRed))
        case .unknown: Image(systemName: "circle.dashed").foregroundStyle(.secondary)
        }
    }

    var statusText: String {
        switch vm.status {
        case .unknown: return L("Not tested yet", "Noch nicht getestet")
        case .checking: return L("Connecting …", "Verbinde …")
        case .missing: return L("Connected, but there is no repository yet", "Verbunden, aber dort gibt es noch kein Repository")
        case .error(let e): return e
        case .ok(let n, let last):
            let l = last.map { " · " + L("latest", "neuester") + " " + ago(Date().timeIntervalSince($0)) } ?? ""
            return L("Connected · \(n) snapshots", "Verbunden · \(n) Stände") + l
        }
    }
}

struct FoldersTab: View {
    @ObservedObject var vm: SettingsModel
    var body: some View {
        Form {
            Section(L("Folders to back up", "Zu sichernde Ordner")) {
                if vm.config.paths.isEmpty { Text(L("No folders yet", "Noch keine Ordner")).foregroundStyle(.secondary) }
                ForEach(vm.config.paths, id: \.self) { p in
                    HStack {
                        Image(systemName: FileManager.default.fileExists(atPath: (p as NSString).expandingTildeInPath) ? "folder" : "exclamationmark.triangle")
                            .foregroundStyle(.secondary)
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
                    .font(.system(.body, design: .monospaced)).frame(minHeight: 110)
            } header: {
                Text(L("Exclude", "Ausschließen"))
            } footer: {
                Text(L("One restic exclude pattern per line, e.g. node_modules or $HOME/Library/Caches. Folders with a CACHEDIR.TAG are skipped automatically.",
                       "Ein restic-Ausschlussmuster pro Zeile, z. B. node_modules oder $HOME/Library/Caches. Ordner mit CACHEDIR.TAG werden automatisch übersprungen."))
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

struct ScheduleTab: View {
    @ObservedObject var vm: SettingsModel
    var body: some View {
        Form {
            Section {
                Stepper(value: $vm.config.minHours, in: 1...168) {
                    Text(L("At most every \(vm.config.minHours) h", "Höchstens alle \(vm.config.minHours) Std"))
                }
            } header: { Text(L("Backups", "Backups")) } footer: {
                Text(L("Checked every 2 hours. A backup only starts when the server is reachable and the battery is above 20 %.",
                       "Wird alle 2 Stunden geprüft. Ein Backup startet nur, wenn der Server erreichbar ist und der Akku über 20 % liegt."))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section(L("Keep snapshots", "Stände behalten")) {
                Stepper(value: $vm.config.keepDaily, in: 1...90) { Text(L("\(vm.config.keepDaily) daily", "\(vm.config.keepDaily) tägliche")) }
                Stepper(value: $vm.config.keepWeekly, in: 0...104) { Text(L("\(vm.config.keepWeekly) weekly", "\(vm.config.keepWeekly) wöchentliche")) }
                Stepper(value: $vm.config.keepMonthly, in: 0...120) { Text(L("\(vm.config.keepMonthly) monthly", "\(vm.config.keepMonthly) monatliche")) }
            }
        }
        .formStyle(.grouped)
    }
}

final class SettingsWindow {
    private var window: NSWindow?
    func show() {
        if window == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(vm: SettingsModel())))
            w.title = L("restic-glyph Settings", "restic-glyph Einstellungen")
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}
