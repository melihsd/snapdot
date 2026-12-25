import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// A folder or file in the restore tree; folder contents are loaded when it is expanded.
final class TreeNode: ObservableObject, Identifiable {
    let item: BackupItem
    @Published var children: [TreeNode]?
    @Published var expanded = false
    @Published var error: String?
    var id: String { item.path }
    init(_ item: BackupItem) { self.item = item }
}

final class RestoreModel: ObservableObject {
    let config: Config
    @Published var snapshots: [SnapshotInfo] = []
    @Published var snapshot: String? { didSet { if snapshot != oldValue { loadRoots() } } }
    @Published var roots: [TreeNode] = []
    @Published var selection = Set<String>()
    @Published var query = ""
    @Published var results: [BackupItem]?
    @Published var busy: String?            // what is running right now, shown in the bottom bar
    @Published var message = ""
    @Published var failed = false

    init(config: Config) { self.config = config }

    private func work<T>(_ label: String, _ job: @escaping () -> Result<T, ResticError>, done: @escaping (T) -> Void) {
        busy = label; message = ""; failed = false
        DispatchQueue.global().async {
            let r = job()
            DispatchQueue.main.async {
                self.busy = nil
                switch r {
                case .success(let v): done(v)
                case .failure(let e): self.message = e.message; self.failed = true
                }
            }
        }
    }

    func loadSnapshots() {
        let c = config
        work(L("Loading backups …", "Lade Backups …"), { listSnapshots(c) }) { s in
            self.snapshots = s
            if self.snapshot == nil { self.snapshot = s.first?.id }
            if s.isEmpty { self.message = L("There is no finished backup yet.", "Es gibt noch kein fertiges Backup.") }
        }
    }

    /// Top level of the tree: the folders that were backed up in this snapshot.
    func loadRoots() {
        selection = []; results = nil
        guard let snap = snapshots.first(where: { $0.id == snapshot }) else { roots = []; return }
        roots = snap.paths.sorted().map { TreeNode(BackupItem(path: $0, isDir: true, size: 0, modified: nil)) }
    }

    func expand(_ node: TreeNode) {
        guard node.children == nil, let snap = snapshot else { return }
        let c = config, dir = node.item.path
        DispatchQueue.global().async {
            let r = listFolder(c, snapshot: snap, dir)
            DispatchQueue.main.async {
                switch r {
                case .success(let items): node.children = items.map(TreeNode.init)
                case .failure(let e): node.error = e.message; node.children = []
                }
            }
        }
    }

    func search() {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty, let snap = snapshot else { results = nil; return }
        let c = config
        selection = []
        work(L("Searching …", "Suche …"), { findFiles(c, snapshot: snap, q) }) { self.results = $0 }
    }

    func restore(to target: URL) {
        guard let snap = snapshot, !selection.isEmpty else { return }
        let c = config, paths = Array(selection)
        let label = paths.count == 1 ? L("Restoring \((paths[0] as NSString).lastPathComponent) …", "Stelle \((paths[0] as NSString).lastPathComponent) wieder her …")
                                     : L("Restoring \(paths.count) items …", "Stelle \(paths.count) Objekte wieder her …")
        work(label, { restoreItems(c, snapshot: snap, paths: paths, to: target) }) { dest in
            let restored = paths.map { dest.appendingPathComponent(($0 as NSString).lastPathComponent) }
            NSWorkspace.shared.activateFileViewerSelecting(restored)
            self.message = dest == target ? L("Restored to \(target.lastPathComponent)", "Wiederhergestellt nach \(target.lastPathComponent)")
                                          : L("Names already existed – restored into \(dest.lastPathComponent)", "Namen gab es schon – wiederhergestellt in \(dest.lastPathComponent)")
        }
    }

    func chooseTargetAndRestore() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
        panel.prompt = L("Restore here", "Hierhin wiederherstellen")
        panel.message = L("Choose where the selected items should go. Existing files are never overwritten.",
                          "Wähle, wohin die ausgewählten Objekte sollen. Vorhandene Dateien werden nie überschrieben.")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        restore(to: url)
    }
}

private let dateFormat: DateFormatter = { let f = DateFormatter(); f.dateStyle = .medium; f.timeStyle = .short; return f }()

func icon(for item: BackupItem) -> NSImage {
    if item.isDir { return NSWorkspace.shared.icon(for: .folder) }
    return NSWorkspace.shared.icon(for: UTType(filenameExtension: (item.name as NSString).pathExtension) ?? .data)
}

struct RestorePage: View {
    @StateObject private var model: RestoreModel
    init(config: Config) { _model = StateObject(wrappedValue: RestoreModel(config: config)) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Picker(L("Backup from", "Backup vom"), selection: $model.snapshot) {
                    ForEach(Array(model.snapshots.enumerated()), id: \.element.id) { i, s in
                        Text((s.time.map(dateFormat.string(from:)) ?? s.shortID) + (i == 0 ? L(" (latest)", " (neuestes)") : ""))
                            .tag(Optional(s.id))
                    }
                }
                .frame(maxWidth: 420)
                Spacer()
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField(L("Search this backup", "Dieses Backup durchsuchen"), text: $model.query)
                        .textFieldStyle(.plain)
                        .onSubmit { model.search() }
                    if model.results != nil || !model.query.isEmpty {
                        Button { model.query = ""; model.results = nil } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.borderless).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 8).padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.secondary.opacity(0.12)))
                .frame(width: 260)
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            Divider()

            Group {
                if let results = model.results {
                    if results.isEmpty {
                        ContentUnavailableView(L("Nothing found", "Nichts gefunden"), systemImage: "magnifyingglass",
                                               description: Text(L("No file or folder name contains “\(model.query)”.", "Kein Datei- oder Ordnername enthält „\(model.query)“.")))
                    } else {
                        List(results, selection: $model.selection) { item in
                            ItemRow(item: item, showFolder: true).tag(item.path)
                        }
                    }
                } else if model.roots.isEmpty && model.busy == nil {
                    ContentUnavailableView(L("No backup to browse", "Kein Backup zum Durchsuchen"), systemImage: "externaldrive",
                                           description: Text(model.message))
                } else {
                    List(selection: $model.selection) {
                        ForEach(model.roots) { NodeRow(node: $0, model: model) }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()
            HStack(spacing: 10) {
                if let busy = model.busy {
                    ProgressView().controlSize(.small)
                    Text(busy).foregroundStyle(.secondary)
                } else if !model.message.isEmpty && !model.roots.isEmpty {
                    Image(systemName: model.failed ? "xmark.octagon.fill" : "checkmark.circle.fill")
                        .foregroundStyle(model.failed ? Color(nsColor: ledRed) : .green)
                    Text(model.message).lineLimit(1).truncationMode(.middle)
                } else {
                    Text(model.selection.isEmpty ? L("Select what you want back", "Wähle aus, was zurück soll")
                                                 : L("\(model.selection.count) selected", "\(model.selection.count) ausgewählt"))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(L("Restore to Downloads", "In Downloads wiederherstellen")) {
                    model.restore(to: FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0])
                }
                .disabled(model.selection.isEmpty || model.busy != nil)
                Button(L("Restore to …", "Wiederherstellen nach …")) { model.chooseTargetAndRestore() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.selection.isEmpty || model.busy != nil)
            }
            .font(.system(size: 12))
            .padding(.horizontal, 16).padding(.vertical, 10)
        }
        .onAppear { if model.snapshots.isEmpty { model.loadSnapshots() } }
    }
}

/// One tree row; folders expand in place and load their contents the first time.
struct NodeRow: View {
    @ObservedObject var node: TreeNode
    let model: RestoreModel

    var body: some View {
        if node.item.isDir {
            DisclosureGroup(isExpanded: $node.expanded) {
                if let children = node.children {
                    if let err = node.error { Text(err).font(.caption).foregroundStyle(Color(nsColor: ledRed)) }
                    else if children.isEmpty { Text(L("Empty folder", "Leerer Ordner")).font(.caption).foregroundStyle(.secondary) }
                    ForEach(children) { NodeRow(node: $0, model: model) }
                } else {
                    HStack(spacing: 6) { ProgressView().controlSize(.mini); Text(L("Loading …", "Lade …")).foregroundStyle(.secondary) }
                        .font(.caption)
                }
            } label: {
                ItemRow(item: node.item, showFolder: false)
            }
            .tag(node.item.path)
            .onChange(of: node.expanded) { _, open in if open { model.expand(node) } }
        } else {
            ItemRow(item: node.item, showFolder: false).tag(node.item.path)
        }
    }
}

struct ItemRow: View {
    let item: BackupItem
    let showFolder: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(nsImage: icon(for: item)).resizable().frame(width: 16, height: 16)
            VStack(alignment: .leading, spacing: 1) {
                // top-level backup folders show their full path, everything else just its name
                Text(item.modified == nil && item.isDir ? displayPath(item.path) : item.name).lineLimit(1)
                if showFolder {
                    Text(displayPath(item.folder)).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.head)
                }
            }
            Spacer()
            if !item.isDir {
                Text(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
                    .monospacedDigit().foregroundStyle(.secondary).frame(width: 80, alignment: .trailing)
            }
            Text(item.modified.map(dateFormat.string(from:)) ?? "")
                .monospacedDigit().foregroundStyle(.secondary).frame(width: 150, alignment: .trailing)
        }
        .font(.system(size: 12))
        .contextMenu {
            Button(L("Copy path", "Pfad kopieren")) { copyToClipboard(item.path) }
        }
    }
}

/// Paths as people know them: iCloud Drive by name, the home folder as ~.
func displayPath(_ p: String) -> String {
    p.replacingOccurrences(of: home + "/Library/Mobile Documents/com~apple~CloudDocs", with: "iCloud Drive")
        .replacingOccurrences(of: home, with: "~")
}
