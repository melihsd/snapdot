import AppKit
import SwiftUI

/// A sidebar name that is renamed the Mac way: double-click (or right-click → Rename), type, Return.
struct RenamableLabel: View {
    @Binding var name: String
    let placeholder: String
    let icon: String
    @State private var editing = false
    @FocusState private var focused: Bool

    var body: some View {
        if editing {
            Label {
                TextField("", text: $name, prompt: Text(placeholder))
                    .focused($focused)
                    .onSubmit { editing = false }
                    .onAppear { focused = true }
                    .onChange(of: focused) { _, f in if !f { editing = false } }
            } icon: { Image(systemName: icon) }
        } else {
            Label(name.trimmingCharacters(in: .whitespaces).isEmpty ? placeholder : name, systemImage: icon)
                .simultaneousGesture(TapGesture(count: 2).onEnded { editing = true })
                .contextMenu { Button(L("Rename", "Umbenennen")) { editing = true } }
        }
    }
}

/// One mirror: a further server that gets a copy of every snapshot after the backup to the main server.
struct MirrorPage: View {
    @ObservedObject var vm: SettingsModel
    let id: String
    @State private var status: RepoStatus = .unknown
    @State private var restPassword = ""
    @State private var repoPassword = ""
    @State private var message = ""
    @State private var checks = 0
    @State private var confirmRemove = false
    // looked up once (on open and after saving), not while the view is built: the lookup runs a helper process
    @State private var hasRest = false
    @State private var hasRepo = false

    private var index: Int? { vm.config.mirrors.firstIndex { $0.id == id } }
    private var mirror: Mirror { index.map { vm.config.mirrors[$0] } ?? Mirror(id: id) }
    private func field(_ key: WritableKeyPath<Mirror, String>) -> Binding<String> {
        Binding(get: { mirror[keyPath: key] }, set: { v in if let i = index { vm.config.mirrors[i][keyPath: key] = v } })
    }

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 20) {
                    HStack(alignment: .top) {
                        TimelineView(.periodic(from: .now, by: 1.0 / 3)) { ctx in
                            Image(nsImage: panelImage(mirrorPanelModel(mirrorState(id)), t: ctx.date.timeIntervalSinceReferenceDate))
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 6) {
                            Button { check() } label: { Label(L("Refresh", "Aktualisieren"), systemImage: "arrow.clockwise") }
                                .disabled(status == .checking || mirror.repository.isEmpty)
                            if status == .missing {
                                Button(L("Create repository", "Repository anlegen")) { create() }.disabled(!hasRepo)
                            }
                        }
                    }
                    Text(statusLine).font(.system(size: 12))
                        .foregroundStyle(isError ? Color(nsColor: ledRed) : .secondary).lineLimit(2)
                }
                .padding(.vertical, 12)
            }

            Section {
                AddressRow(label: L("Address", "Adresse"), repo: field(\.repository),
                           prompt: "rest:https://backup.example.com/user/mac/", onRemove: nil, refresh: checks)
                TextField(L("Server user", "Server-Benutzer"), text: field(\.restUser), prompt: Text(L("optional", "optional")))
                PasswordField(label: L("Server password", "Server-Passwort"), text: $restPassword,
                              prompt: hasRest ? L("saved – type to replace", "gespeichert – zum Ersetzen eintippen") : L("optional", "optional"),
                              onSave: { save(restPassword, mirrorRestKey(id)); restPassword = "" })
            } header: { Text(L("Connection", "Verbindung")) }

            Section {
                HStack {
                    PasswordField(label: L("Repository password", "Repository-Passwort"), text: $repoPassword,
                                  prompt: hasRepo ? L("saved – type to replace", "gespeichert – zum Ersetzen eintippen") : L("required", "erforderlich"),
                                  secure: false, onSave: { saveRepoPassword() })
                    if !hasRepo { Button(L("Generate", "Erzeugen")) { repoPassword = generatePassword() }.disabled(!repoPassword.isEmpty) }
                }
                SaveMessage(text: message)
            } header: { PasswordHeader() } footer: {
                Text(L("Each mirror has its own password. Keep a copy in your password manager.",
                       "Jeder Spiegel hat sein eigenes Passwort. Bewahre eine Kopie im Passwort-Manager auf."))
                    .font(.footnote).foregroundStyle(.secondary)
            }

            Section {
                Button(L("Remove mirror …", "Spiegel entfernen …"), role: .destructive) { confirmRemove = true }
                    .foregroundStyle(.red)
            } footer: {
                Text(L("Snapdot stops copying to this server. The backups already on it stay there.",
                       "Snapdot kopiert nicht mehr auf diesen Server. Die Backups, die schon dort liegen, bleiben erhalten."))
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .onAppear { refreshKeys(); if !mirror.repository.isEmpty { check() } }
        .confirmationDialog(L("Remove \(mirror.displayName)?", "\(mirror.displayName) entfernen?"), isPresented: $confirmRemove) {
            Button(L("Remove", "Entfernen"), role: .destructive) { remove() }
        } message: {
            Text(L("The backups on the server are not deleted.", "Die Backups auf dem Server werden nicht gelöscht."))
        }
    }

    private var isError: Bool { if case .error = status { return true }; return false }

    private var statusLine: String {
        switch status {
        case .unknown: return mirror.repository.isEmpty ? L("Enter the mirror's address below", "Unten die Adresse des Spiegels eintragen") : L("Not checked yet", "Noch nicht geprüft")
        case .checking: return L("Connecting …", "Verbinde …")
        case .missing: return L("Reachable, but there is no repository yet – set a password and create it", "Erreichbar, aber noch kein Repository – Passwort festlegen und anlegen")
        case .error(let e): return e
        case .ok(let n, _): return L("Connected · \(n) snapshots · ", "Verbunden · \(n) Stände · ") + mirrorText(mirrorState(id))
        }
    }

    private func run(_ job: @escaping () -> RepoStatus) {
        status = .checking
        DispatchQueue.global().async { let s = job(); DispatchQueue.main.async { status = s; checks += 1 } }
    }
    private func check() { let m = mirror; run { checkMirror(m) } }
    private func create() { let m = mirror, c = vm.config; run { initMirror(c, m) } }

    /// A replacement is only saved if it opens the mirror's repository; otherwise the saved one stays and the typed one remains in the field.
    private func saveRepoPassword() {
        let new = repoPassword, m = mirror
        guard hasRepo else { save(new, mirrorRepoKey(id)); repoPassword = ""; return }
        NSApp.keyWindow?.makeFirstResponder(nil)
        message = ""; status = .checking
        DispatchQueue.global().async {
            let v = verifyPassword(env: mirrorEnv(m), new)
            DispatchQueue.main.async {
                switch v {
                case .ok, .missing: save(new, mirrorRepoKey(id)); repoPassword = ""
                case .error(let e): message = L("Not saved: ", "Nicht gespeichert: ") + e; check()
                default: check()
                }
            }
        }
    }

    private func save(_ value: String, _ key: String) {
        NSApp.keyWindow?.makeFirstResponder(nil)
        message = Keychain.set(key, value) ? L("Saved", "Gespeichert") : L("Could not write to the Keychain", "Schlüsselbund konnte nicht geschrieben werden")
        refreshKeys()
        check()
    }

    private func refreshKeys() { hasRest = Keychain.has(mirrorRestKey(id)); hasRepo = Keychain.has(mirrorRepoKey(id)) }

    private func remove() {
        Keychain.delete(mirrorRepoKey(id)); Keychain.delete(mirrorRestKey(id))
        vm.config.mirrors.removeAll { $0.id == id }
        vm.selection = Page.repository.rawValue
    }
}
