import AppKit
import SwiftUI

// snapdot                    menu bar app (started by launchd)
// snapdot --preview <dir>    renders the menu header and settings pages (used for the README and as a self-check)
// snapdot --selftest         checks the password change on a throwaway local repository

// snapdot --check: runs the same repository check as the settings window and prints the result
// snapdot --version | install-agents | uninstall-agents
switch CommandLine.arguments.dropFirst().first {
case "--version", "version": print("snapdot \(appVersion)"); exit(0)
case "install-agents": exit(installAgents())
case "uninstall-agents": exit(uninstallAgents())
case nil:
    // `snapdot` typed in a terminal sets everything up; launchd starts the menu bar app with its label in XPC_SERVICE_NAME
    if ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] != "io.github.melihsd.snapdot.menubar" { exit(installAgents()) }
default: break
}

// snapdot --download-icloud: request downloads of cloud-only files in the backed-up iCloud folders (used by the backup runner)
if CommandLine.arguments.count >= 2 && CommandLine.arguments[1] == "--download-icloud" {
    print(requestICloudDownloads(icloudPaths(Config.load())))
    exit(0)
}

if CommandLine.arguments.count >= 2 && CommandLine.arguments[1] == "--check" {
    print(checkRepo(Config.load()))
    exit(0)
}

if CommandLine.arguments.count >= 2 && CommandLine.arguments[1] == "--selftest" {
    keyPrefix = "snapdot-selftest"       // never touches the real Keychain entries
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("snapdot-selftest-" + UUID().uuidString)
    var c = Config(); c.repository = dir.path
    var failures = 0
    func check(_ ok: Bool, _ what: String) { print((ok ? "PASS " : "FAIL ") + what); if !ok { failures += 1 } }
    func opens(_ pw: String) -> Bool { if case .ok = verifyRepoPassword(c, pw) { return true }; return false }

    let old = "old-password-1234567", new = "new-password-abcdefg"
    _ = Keychain.set(repoKey, old)
    check({ if case .ok = initRepo(c) { return true }; return false }(), "create repository")
    check(opens(old), "old password opens it")
    check(!opens("wrong-password"), "wrong password is rejected")

    check(changeRepoPassword(c, to: new) == nil, "change password")
    check(opens(new), "new password opens it")
    check(!opens(old), "old password no longer opens it")
    check(Keychain.get(repoKey) == new, "Keychain holds the new password")
    check(!Keychain.has(pendingKey), "pending entry removed")

    _ = Keychain.set(repoKey, "not-the-real-one-xyz")
    check(changeRepoPassword(c, to: "another-password-123") != nil, "refuses when the saved password is wrong")
    check(Keychain.get(repoKey) == "not-the-real-one-xyz", "saved password untouched after refusal")
    check(opens(new), "repository still opens with its real password")
    check(!Keychain.has(pendingKey), "no pending entry after refusal")
    var vm = Mirror(); vm.repository = dir.path   // same repository, checked through the mirror path
    check({ if case .error = verifyPassword(env: mirrorEnv(vm), "wrong-password") { return true }; return false }(), "mirror: a password that does not open the repository is refused")
    check({ if case .ok = verifyPassword(env: mirrorEnv(vm), new) { return true }; return false }(), "mirror: the right password is accepted")

    // search and restore
    _ = Keychain.set(repoKey, new)   // the refusal checks above left a wrong one in place
    // src/Hello-Snapdot.txt, src/Docs/a.txt, src/Docs/Sub/b.txt
    let src = dir.appendingPathComponent("src"), docs = src.appendingPathComponent("Docs")
    try? FileManager.default.createDirectory(at: docs.appendingPathComponent("Sub"), withIntermediateDirectories: true)
    try? "snapdot selftest".write(to: src.appendingPathComponent("Hello-Snapdot.txt"), atomically: true, encoding: .utf8)
    try? "a".write(to: docs.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
    try? "b".write(to: docs.appendingPathComponent("Sub/b.txt"), atomically: true, encoding: .utf8)
    _ = runSync(resticBin!, ["backup", src.path], env: resticEnv(c), timeout: 60)
    let snap = (try? listSnapshots(c).get())?.first
    check(snap?.paths == [src.path], "restore: the snapshot lists the backed-up folder")
    let level = (try? listFolder(c, snapshot: snap?.id ?? "latest", src.path).get()) ?? []
    check(level.map(\.name) == ["Docs", "Hello-Snapdot.txt"] && level.first?.isDir == true, "restore: a folder lists one level, folders first")
    let found = (try? findFiles(c, snapshot: "latest", "hello-snapdot").get()) ?? []
    check(found.count == 1 && found.first?.name == "Hello-Snapdot.txt", "restore: search finds the file (case-insensitive)")
    check(((try? findFiles(c, snapshot: "latest", "does-not-exist").get()) ?? [found.first].compactMap { $0 }).isEmpty, "restore: search for a missing name finds nothing")
    let out = dir.appendingPathComponent("out")
    try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    let picked = [src.appendingPathComponent("Hello-Snapdot.txt").path, docs.appendingPathComponent("Sub").path]
    if case .success(let dest) = restoreItems(c, snapshot: "latest", paths: picked, to: out) {
        check(dest == out && (try? String(contentsOf: out.appendingPathComponent("Hello-Snapdot.txt"), encoding: .utf8)) == "snapdot selftest"
              && FileManager.default.fileExists(atPath: out.appendingPathComponent("Sub/b.txt").path),
              "restore: items from different folders land directly in the target")
    } else { check(false, "restore: items from different folders land directly in the target") }
    try? "mine".write(to: out.appendingPathComponent("Hello-Snapdot.txt"), atomically: true, encoding: .utf8)
    if case .success(let dest) = restoreItems(c, snapshot: "latest", paths: [picked[0]], to: out) {
        check(dest != out && (try? String(contentsOf: out.appendingPathComponent("Hello-Snapdot.txt"), encoding: .utf8)) == "mine"
              && FileManager.default.fileExists(atPath: dest.appendingPathComponent("Hello-Snapdot.txt").path),
              "restore: an existing file is never overwritten, the restore goes into a new folder")
    } else { check(false, "restore: an existing file is never overwritten, the restore goes into a new folder") }

    // log parser
    let sample = """
    2026-12-25 16:32:05 running
    \u{1B}[2K\rsignal terminated received, cleaning up
    {"message_type":"exit_error","code":130,"message":"Fatal: unable to save snapshot: context canceled"}
    2026-12-25 18:44:29 running
    {"message_type":"error","error":{"message":"failed to save /x/a.pdf: read /x/a.pdf: resource deadlock avoided"},"during":"archival","item":"/x/a.pdf"}
    {"message_type":"error","error":{"message":"failed to save /x/b.pdf: read /x/b.pdf: resource deadlock avoided"},"during":"archival","item":"/x/b.pdf"}
    {"message_type":"error","error":{"message":"failed to save /x/c.pdf: read /x/c.pdf: resource deadlock avoided"},"during":"archival","item":"/x/c.pdf"}
    {"message_type":"summary","total_files_processed":128361,"data_added":33554676911,"total_duration":1333.3,"snapshot_id":"a7a386789cbf"}
    {"message_type":"exit_error","code":3,"message":"Warning: at least one source file could not be read"}
    2026-12-25 19:06:44 warn partial
    Applying Policy: keep 7 daily, 4 weekly, 12 monthly snapshots
    keep 1 snapshots:
    2026-12-25 20:00:00 skipped unreachable
    """
    let runs = parseLog(sample)
    check(runs.count == 3, "log: two backup runs and one skipped check, newest first")
    check(runs.last?.entries.contains { $0.title == L("Stop requested", "Abbruch angefordert") } == true, "log: terminal control characters are stripped")
    check(runs.first?.isBackup == false, "log: skipped check is a standalone event")
    let run2 = runs.count > 1 ? runs[1] : LogRun(id: 0, isBackup: true, entries: [])
    check(run2.entries.filter { $0.item != nil }.count == 3 && run2.result == .warning, "log: unreadable files are warnings, run result is a warning")
    check(run2.entries.contains { $0.level == .success && $0.title.contains("a7a38678") }, "log: summary becomes a success entry with the snapshot id")
    check(runs.last?.entries.last?.date == runs.last?.entries.first?.date, "log: lines without a timestamp inherit the previous one")
    check(run2.entries.filter { $0.detail.contains("keep 1 snapshots") && $0.title.contains("1") }.count == 1, "log: restic forget output becomes one cleanup entry")

    // schedule
    let t0 = 1_000_000.0
    check(nextBackupText(last: nil, minHours: 20, running: false, now: t0).contains("30"), "schedule: no backup yet means the next check")
    check(nextBackupText(last: t0 - 21 * 3600, minHours: 20, running: false, now: t0).contains("30"), "schedule: overdue means the next check")
    check(nextBackupText(last: t0 - 2 * 3600, minHours: 20, running: false, now: t0).contains("18"), "schedule: 2 h after a backup, the next is in about 18 h")

    // exclude sets
    let migrated = migrateExcludes(".DS_Store\nnode_modules\n*.asd\n$HOME/Pictures/Photos Library.photoslibrary/resources/derivatives\n")
    check(migrated.ids == ["mac", "dev", "ableton"], "excludes: old patterns switch on the matching sets")
    check(migrated.custom == "$HOME/Pictures/Photos Library.photoslibrary/resources/derivatives\n", "excludes: lines covered by a set leave the own patterns")
    check(migrateExcludes("# just a note\n").ids.isEmpty, "excludes: unrelated text switches nothing on")

    // several addresses
    check(routeLabel("rest:http://10.0.0.3:8000/mac/") == "LAN" && routeLabel("rest:https://nas.local/x/") == "LAN", "route: private addresses are LAN")
    check(routeLabel("rest:http://100.101.1.2:8000/x/") == "Tailscale" && routeLabel("rest:https://box.tail1234.ts.net/x/") == "Tailscale", "route: Tailscale addresses are recognised")
    check(routeLabel("rest:https://backup.example.com/x/") == L("Internet", "Internet"), "route: public names are Internet")
    var multi = Config(); multi.repository = "rest:http://127.0.0.1:9/x/"; multi.alternates = [dir.path]
    check(activeRepository(multi) == dir.path, "route: an unreachable first address falls through to the next")
    check(repoPath("rest:https://h.example/macbook") == "/macbook/" && repoPath("rest:https://h.example") == "/", "route: repository paths are compared normalised")
    var none = Config(); none.repository = "rest:http://127.0.0.1:9/x/"; none.alternates = ["rest:http://127.0.0.2:9/x/"]
    if case .error(let e) = checkRepo(none) { check(e.contains("127.0.0.1") && e.contains("127.0.0.2"), "route: when no address answers, the status names all of them") } else { check(false, "route: when no address answers, the status names all of them") }

    // LED scanner
    check((0..<10).map { scanPosition(Double($0), 6) } == [0, 1, 2, 3, 4, 5, 4, 3, 2, 1], "led: the scanner reaches both ends, one column per step")

    // mirrors
    let n0 = 10_000_000.0
    check(!mirrorDown(nil, now: n0), "mirror: nothing tried yet is not down")
    check(mirrorDown(MirrorState(kind: "failed", at: n0, code: "exit:1", lastOK: n0 - 60), now: n0), "mirror: a failed copy is down")
    check(!mirrorDown(MirrorState(kind: "skipped", at: n0, code: "unreachable", lastOK: n0 - 3600), now: n0), "mirror: briefly unreachable is not down")
    check(mirrorDown(MirrorState(kind: "skipped", at: n0, code: "unreachable", lastOK: n0 - 4 * 86400), now: n0), "mirror: no copy for 4 days is down")
    check(Mirror(line: "abc|Box|rest:https://h/x/|u")?.line == "abc|Box|rest:https://h/x/|u", "mirror: the stored line reads back unchanged")
    check(withLogin("rest:https://h.example/x/", user: "u", password: "p/w+=") == "rest:https://u:p%2Fw%2B%3D@h.example/x/", "mirror: logins are built into the address, encoded")

    // explicit cleanup: exit() does not run defer blocks
    for k in [repoKey, restKey, pendingKey] { Keychain.delete(k) }
    try? FileManager.default.removeItem(at: dir)
    print(failures == 0 ? "All checks passed" : "\(failures) check(s) failed")
    exit(failures == 0 ? 0 : 1)
}

if CommandLine.arguments.count >= 3 && CommandLine.arguments[1] == "--preview" {
    let target = Row(label: L("Target", "Ziel"), value: "nas.local:8000/user/mac")
    let samples: [(String, Model)] = [
        ("running", Model(mode: .running, fill: 0.42, title: L("Backing up", "Backup läuft"), subtitle: L("for 1 h 12 min", "seit 1 Std 12 Min"),
                          rows: [Row(label: L("Progress", "Fortschritt"), value: "42 %"),
                                 Row(label: L("Transferred", "Übertragen"), value: L("188.1 of 447.9 GB", "188,1 von 447,9 GB")),
                                 Row(label: L("Files", "Dateien"), value: L("38,112 of 91,460", "38.112 von 91.460")),
                                 Row(label: L("Remaining", "Restzeit"), value: L("~1 h 38 min", "~1 Std 38 Min")),
                                 Row(label: L("Via", "Über"), value: routeText("rest:http://nas.local:8000/user/mac/"), tint: routeColor("rest:http://nas.local:8000/user/mac/"))],
                                 badge: "42%", route: "rest:http://nas.local:8000/user/mac/")),
        ("ok", Model(mode: .idle, fill: 0.9, title: L("All backed up", "Alles gesichert"), subtitle: L("Last backup 7 h ago", "Letztes Backup vor 7 Std"),
                     rows: [target], badge: "7H")),
        ("overdue", Model(mode: .idle, fill: 0.2, title: L("Backup overdue", "Backup überfällig"), subtitle: L("Last backup 2 days ago", "Letztes Backup vor 2 Tagen"),
                          rows: [Row(label: L("Last run", "Zuletzt"), value: describe("unreachable")), target], badge: "2D")),
        ("failed", Model(mode: .failed, title: L("Backup failed", "Backup fehlgeschlagen"), subtitle: describe("exit:1"),
                         rows: [Row(label: L("Last backup", "Letztes Backup"), value: ago(2 * 86400)), target], badge: "ERR")),
    ]
    for (name, m) in samples {
        for (look, appearance) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
            let v = HeaderView(); v.model = m
            v.appearance = NSAppearance(named: appearance)
            let container = NSView(frame: v.frame)   // menu-like background behind the transparent header
            container.wantsLayer = true
            container.appearance = v.appearance
            container.addSubview(v)
            NSAppearance(named: appearance)!.performAsCurrentDrawingAppearance {
                container.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
            }
            let rep = container.bitmapImageRepForCachingDisplay(in: container.bounds)!
            container.cacheDisplay(in: container.bounds, to: rep)
            try! rep.representation(using: .png, properties: [:])!
                .write(to: URL(fileURLWithPath: "\(CommandLine.arguments[2])/menu-\(name)-\(look).png"))
        }
    }

    // menu bar LED bar while a backup runs, 10x, on dark and light (the route dot only appears for remote routes)
    if var running = samples.first?.1 {
        // hardest case: remote route while the scanner sits in the last column
        running.route = "rest:https://backup.example.com/user/mac/"; running.fill = nil
        let img = barImage(running, t: 5.0 / 3)
        let s: CGFloat = 10, pad: CGFloat = 4
        let size = NSSize(width: (img.size.width + 2 * pad) * s, height: (img.size.height + 2 * pad) * s)
        let out = NSImage(size: NSSize(width: size.width * 2, height: size.height)); out.lockFocus()
        for (i, (bg, look)) in [(NSColor.black, NSAppearance.Name.darkAqua), (NSColor.white, .aqua)].enumerated() {
            bg.setFill(); NSRect(x: CGFloat(i) * size.width, y: 0, width: size.width, height: size.height).fill()
            NSAppearance(named: look)!.performAsCurrentDrawingAppearance {
                img.draw(in: NSRect(x: CGFloat(i) * size.width + pad * s, y: pad * s, width: img.size.width * s, height: img.size.height * s))
            }
        }
        out.unlockFocus()
        try? NSBitmapImageRep(data: out.tiffRepresentation!)!.representation(using: .png, properties: [:])!
            .write(to: URL(fileURLWithPath: "\(CommandLine.arguments[2])/bar-running.png"))
    }

    // settings pages with sample data, rendered in an offscreen window
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)   // no Dock icon, never takes focus
    var sample = Config()
    sample.repository = "rest:http://nas.local:8000/user/mac"; sample.restUser = "user"
    sample.alternates = ["rest:https://backup.example.com/user/mac/"]
    var sampleMirror = Mirror(id: "preview"); sampleMirror.name = "Storage Box"; sampleMirror.repository = "rest:https://storage.example.net/user/mac/"
    sample.mirrors = [sampleMirror]
    sample.paths = ["~/Documents", "~/Music", "~/Pictures", "~/projects"]
    sample.excludes = "$HOME/Movies/Renders\n*.tmp\n"
    for name in Page.allCases.map(\.rawValue) + ["mirror"] {
        let page = Page(rawValue: name)
        FileHandle.standardError.write(Data("preview \(name)\n".utf8))
        for (look, appearance) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
            let vm = SettingsModel(preview: sample, status: .ok(snapshots: 42, last: Date().addingTimeInterval(-7 * 3600)))
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 640), styleMask: [.borderless], backing: .buffered, defer: false)
            w.appearance = NSAppearance(named: appearance)
            // pages alone: the full window uses toolbar and sidebar materials that offscreen capture cannot render
            let pageView: AnyView = switch page {
            case nil: AnyView(MirrorPage(vm: vm, id: "preview"))
            case .repository: AnyView(RepositoryPage(vm: vm))
            case .folders: AnyView(FoldersPage(vm: vm))
            case .schedule: AnyView(SchedulePage(vm: vm))
            case .log: AnyView(LogPage())
            // the restore page needs a reachable repository, so it is rendered with the real settings (local check only)
            case .restore: AnyView(RestorePage(config: Config.load()))
            }
            w.contentViewController = NSHostingController(rootView: pageView.formStyle(.grouped).frame(width: 640, height: 1150))
            w.setContentSize(NSSize(width: 640, height: 1150))
            // rendered invisibly and off-screen so screenshots never show up on the display
            w.alphaValue = 0
            w.setFrameOrigin(NSPoint(x: -20000, y: -20000))
            w.orderFrontRegardless()
            RunLoop.main.run(until: Date().addingTimeInterval(page == .restore || page == nil ? 4 : 0.6))   // let SwiftUI lay out and render (restore waits for restic)
            let v = w.contentView!
            let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds)!
            v.cacheDisplay(in: v.bounds, to: rep)
            try! rep.representation(using: .png, properties: [:])!
                .write(to: URL(fileURLWithPath: "\(CommandLine.arguments[2])/settings-\(name)-\(look).png"))
            w.close()
        }
    }
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = App()
app.delegate = delegate
app.run()
