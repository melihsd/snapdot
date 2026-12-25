import AppKit

struct Row: Equatable { var label: String, value: String; var tint: NSColor? = nil }

/// What the menu bar and the menu show, derived from the files the backup script writes.
struct Model: Equatable {
    enum Mode { case running, failed, idle }
    var mode: Mode = .idle
    var fill: Double? = 0          // nil = running, total size not known yet
    var title = "", subtitle = ""
    var rows: [Row] = []
    var badge = "--"               // dot-matrix text in the menu panel
    var route: String?             // address the last run used
    var mirrorDown = false         // a mirror needs attention (bottom-right LED turns red)
}

func mtime(_ path: String) -> Double? {
    (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date)?.timeIntervalSince1970
}

func duration(_ s: Double) -> String {
    let m = max(0, Int(s / 60))
    if m < 60 { return "\(m) min" }
    if m < 48 * 60 { return m % 60 == 0 || m >= 600 ? L("\(m / 60) h", "\(m / 60) Std") : L("\(m / 60) h \(m % 60) min", "\(m / 60) Std \(m % 60) Min") }
    return L("\(m / 1440) days", "\(m / 1440) Tagen")
}
func ago(_ s: Double) -> String { L("\(duration(s)) ago", "vor \(duration(s))") }
func gb(_ b: Double) -> String { (b / 1e9).formatted(.number.precision(.fractionLength(1))) }
func num(_ n: Double) -> String { Int(n).formatted() }

/// Status codes written by the backup script, turned into readable text.
func describe(_ code: String) -> String {
    switch code {
    case "unreachable": return L("Server not reachable (not on the home network?)", "Server nicht erreichbar (nicht im Heimnetz?)")
    case "battery": return L("Battery too low", "Akku zu schwach")
    case "nopower": return L("Waiting for the power adapter", "Wartet auf das Netzteil")
    case "noconfig": return L("Not set up yet", "Noch nicht eingerichtet")
    case "nopaths": return L("No folders selected", "Keine Ordner ausgewählt")
    case "partial": return L("Some files could not be read (see log)", "Einige Dateien waren nicht lesbar (siehe Protokoll)")
    case "killed": return L("Backup was interrupted", "Backup wurde abgebrochen")
    default:
        if code.hasPrefix("exit:") { return L("restic failed (code \(code.dropFirst(5)))", "restic fehlgeschlagen (Code \(code.dropFirst(5)))") }
        return code
    }
}

private struct ProgressLine: Decodable {
    var percent_done: Double?, bytes_done: Double?, total_bytes: Double?
    var seconds_remaining: Double?, files_done: Double?, total_files: Double?
}

func readModel(_ config: Config, now: Double = Date().timeIntervalSince1970) -> Model {
    var m = Model()
    let last = mtime(stateDir + "/last-backup")
    var kind = "none", since = 0.0, pid: Int32 = 0, code = ""
    let p = read(stateDir + "/status").trimmingCharacters(in: .whitespacesAndNewlines)
        .split(separator: "|", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
    if p.count == 4 { kind = p[0]; since = Double(p[1]) ?? 0; pid = Int32(p[2]) ?? 0; code = p[3] }
    // "running" but the process is gone: the run was killed (reboot, crash)
    if kind == "running" && kill(pid, 0) != 0 { kind = "failed"; code = "killed" }

    switch kind {
    case "running":
        m.mode = .running
        m.title = L("Backing up", "Backup läuft")
        m.subtitle = L("for \(duration(now - since))", "seit \(duration(now - since))")
        if let d = FileManager.default.contents(atPath: stateDir + "/progress"),
           let p = try? JSONDecoder().decode(ProgressLine.self, from: d), let pct = p.percent_done {
            m.fill = pct
            m.badge = "\(Int(pct * 100))%"
            m.rows = [Row(label: L("Progress", "Fortschritt"), value: "\(Int(pct * 100)) %"),
                      Row(label: L("Transferred", "Übertragen"), value: L("\(gb(p.bytes_done ?? 0)) of \(gb(p.total_bytes ?? 0)) GB", "\(gb(p.bytes_done ?? 0)) von \(gb(p.total_bytes ?? 0)) GB")),
                      Row(label: L("Files", "Dateien"), value: L("\(num(p.files_done ?? 0)) of \(num(p.total_files ?? 0))", "\(num(p.files_done ?? 0)) von \(num(p.total_files ?? 0))"))]
            if let eta = p.seconds_remaining, eta > 0 { m.rows.append(Row(label: L("Remaining", "Restzeit"), value: "~\(duration(eta))")) }
            // restic reports a time estimate only once it has scanned everything; until then it is still checking
            else if pct < 0.99 { m.title = L("Checking files", "Prüfe Dateien") }
        } else {
            m.fill = nil
            m.title = L("Checking files", "Prüfe Dateien")
            m.subtitle += L(" · counting files", " · Dateien werden gezählt")
        }
    case "failed":
        m.mode = .failed
        m.title = L("Backup failed", "Backup fehlgeschlagen")
        m.subtitle = describe(code)
        m.badge = "ERR"
    default:
        if !config.isSetUp { m.fill = 0; m.title = L("Not set up", "Nicht eingerichtet"); m.subtitle = L("Open Settings to connect a repository", "In den Einstellungen ein Repository verbinden"); break }
        guard let last else { m.fill = 0; m.title = L("No backup yet", "Noch kein Backup"); m.subtitle = kind == "skipped" ? describe(code) : L("Starts automatically", "Startet automatisch"); break }
        let age = (now - last) / 3600
        m.fill = max(0, 1 - age / 72)
        m.title = age < Double(config.minHours) + 6 ? L("All backed up", "Alles gesichert")
            : age < 72 ? L("Backup overdue", "Backup überfällig") : L("No backup for days", "Seit Tagen kein Backup")
        m.subtitle = L("Last backup \(ago(now - last))", "Letztes Backup \(ago(now - last))")
        m.badge = age < 1 ? "OK" : age < 48 ? "\(Int(age))H" : "\(Int(age / 24))D"
        if kind == "skipped" || kind == "warn" { m.rows.append(Row(label: L("Last run", "Zuletzt"), value: describe(code))) }
    }
    if m.mode != .idle, let last { m.rows.append(Row(label: L("Last backup", "Letztes Backup"), value: ago(now - last))) }
    for mirror in config.mirrors {
        let s = mirrorState(mirror.id), down = mirrorDown(s, now: now)
        if down { m.mirrorDown = true }
        m.rows.append(Row(label: L("Mirror", "Spiegel"), value: "\(mirror.displayName) · \(mirrorText(s, now: now))", tint: down ? ledRed : nil))
    }
    if config.isSetUp {
        // the address the last run used (with several addresses: LAN, Tailscale or Internet)
        let route = read(stateDir + "/route").trimmingCharacters(in: .whitespacesAndNewlines)
        if route.isEmpty { m.rows.append(Row(label: L("Target", "Ziel"), value: config.displayName)) }
        else { m.route = route; m.rows.append(Row(label: L("Via", "Über"), value: routeText(route), tint: routeColor(route))) }
    }
    return m
}

/// Roughly when the next backup starts, for the schedule page (the runner checks every 30 minutes).
func nextBackupText(last: Double?, minHours: Int, running: Bool, now: Double = Date().timeIntervalSince1970) -> String {
    if running { return L("Running now", "Läuft gerade") }
    let soon = L("At the next check (within 30 min)", "Bei der nächsten Prüfung (in max. 30 Min)")
    guard let last else { return soon }
    let due = last + Double(minHours) * 3600
    return due <= now ? soon : L("In about \(duration(due - now))", "In etwa \(duration(due - now))")
}

// MARK: Mirrors

/// What the runner wrote for a mirror: "<state>|<epoch>|<code>" in mirror-<id>, plus mirror-<id>-ok after a good copy.
struct MirrorState { var kind: String; var at: Double; var code: String; var lastOK: Double? }

func mirrorState(_ id: String) -> MirrorState? {
    let p = read(stateDir + "/mirror-\(id)").trimmingCharacters(in: .whitespacesAndNewlines)
        .split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
    guard p.count >= 2 else { return nil }
    return MirrorState(kind: p[0], at: Double(p[1]) ?? 0, code: p.count > 2 ? p[2] : "", lastOK: mtime(stateDir + "/mirror-\(id)-ok"))
}

/// A mirror is "down" when its last copy failed or it got no copy for 3 days. Being unreachable for a while
/// (e.g. while travelling) is not an alarm by itself.
func mirrorDown(_ s: MirrorState?, now: Double = Date().timeIntervalSince1970) -> Bool {
    guard let s else { return false }   // nothing tried yet
    return s.kind == "failed" || now - (s.lastOK ?? 0) > 72 * 3600
}

func mirrorText(_ s: MirrorState?, now: Double = Date().timeIntervalSince1970) -> String {
    guard let s else { return L("not copied yet", "noch nicht kopiert") }
    switch s.kind {
    case "running": return L("copying …", "kopiert …")
    case "failed": return L("copy failed", "Kopie fehlgeschlagen")
    default:
        if let ok = s.lastOK { return (s.kind == "skipped" ? L("unreachable · ", "nicht erreichbar · ") : "") + L("copied \(ago(now - ok))", "kopiert \(ago(now - ok))") }
        return L("unreachable", "nicht erreichbar")
    }
}

/// LED picture for a mirror: full after a copy and draining over 3 days, blinking red when its copy failed.
func mirrorPanelModel(_ s: MirrorState?, now: Double = Date().timeIntervalSince1970) -> Model {
    var m = Model()
    guard let s else { m.fill = nil; m.badge = "--"; return m }   // never copied: neutral, not a warning
    switch s.kind {
    case "running": m.mode = .running; m.fill = nil; m.badge = "--"
    case "failed": m.mode = .failed; m.badge = "ERR"
    default:
        let age = s.lastOK.map { (now - $0) / 3600 } ?? 999
        m.fill = max(0, 1 - age / 72)
        m.badge = age < 1 ? "OK" : age < 48 ? "\(Int(age))H" : age < 999 ? "\(Int(age / 24))D" : "--"
    }
    return m
}
