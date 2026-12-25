import AppKit

// restic-glyph                    menu bar app (started by launchd)
// restic-glyph --preview <dir>    renders the menu header in sample states (used for the README and as a self-check)

if CommandLine.arguments.count >= 3 && CommandLine.arguments[1] == "--preview" {
    let target = Row(label: L("Target", "Ziel"), value: "nas.local:8000/user/mac")
    let samples: [(String, Model)] = [
        ("running", Model(mode: .running, fill: 0.42, title: L("Backing up", "Backup läuft"), subtitle: L("for 1 h 12 min", "seit 1 Std 12 Min"),
                          rows: [Row(label: L("Progress", "Fortschritt"), value: "42 %"),
                                 Row(label: L("Transferred", "Übertragen"), value: L("188.1 of 447.9 GB", "188,1 von 447,9 GB")),
                                 Row(label: L("Files", "Dateien"), value: L("38,112 of 91,460", "38.112 von 91.460")),
                                 Row(label: L("Remaining", "Restzeit"), value: L("~1 h 38 min", "~1 Std 38 Min")), target], badge: "42%")),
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
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = App()
app.delegate = delegate
app.run()
