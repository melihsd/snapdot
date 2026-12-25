import Foundation

/// The backup log (~/Library/Logs/snapdot.log) turned into runs of readable entries.
/// Lines look like "2026-12-25 18:44:30 <text or restic JSON>"; older lines without a time inherit the previous one.

enum LogLevel: Int, Comparable, CaseIterable {
    case info, success, warning, error
    static func < (a: LogLevel, b: LogLevel) -> Bool { a.rawValue < b.rawValue }
}

struct LogEntry: Identifiable, Hashable {
    let id: Int
    var date: Date?
    var level: LogLevel
    var title: String
    var detail = ""
    var item: String?          // file path the entry is about
    var raw: String
}

struct LogRun: Identifiable {
    let id: Int
    var isBackup: Bool         // false: a single event outside a backup run (e.g. a skipped check)
    var entries: [LogEntry]
    var start: Date? { entries.first?.date }
    var end: Date? { entries.last?.date }
    var result: LogLevel { entries.map(\.level).max() ?? .info }
    var title: String { isBackup ? L("Backup", "Backup") : entries.first?.title ?? "" }
}

private let stampFormat: DateFormatter = {
    let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH:mm:ss"; return f
}()

/// Readable title for a restic file error, used to group identical problems.
func humanizeFileError(_ message: String) -> String {
    let m = message.lowercased()
    if m.contains("resource deadlock avoided") { return L("Only in iCloud – could not be read", "Nur in iCloud – nicht lesbar") }
    if m.contains("operation not permitted") || m.contains("permission denied") { return L("No permission (Full Disk Access?)", "Keine Berechtigung (Festplattenvollzugriff?)") }
    if m.contains("no such file") { return L("File disappeared during the backup", "Datei während des Backups verschwunden") }
    return L("Could not read file", "Datei nicht lesbar")
}

func parseLog(_ text: String) -> [LogRun] {
    var runs: [LogRun] = []
    var current: LogRun?
    var lastDate: Date?
    var nextID = 0
    var plainBuffer: [String] = []

    func add(_ e: LogEntry, startsRun: Bool = false, standalone: Bool = false) {
        if startsRun { if let c = current { runs.append(c) }; current = LogRun(id: e.id, isBackup: true, entries: []) }
        if standalone && current == nil { runs.append(LogRun(id: e.id, isBackup: false, entries: [e])); return }
        if current == nil { current = LogRun(id: e.id, isBackup: true, entries: []) }
        current!.entries.append(e)
    }
    func entry(_ level: LogLevel, _ title: String, _ detail: String = "", item: String? = nil, raw: String) -> LogEntry {
        nextID += 1
        return LogEntry(id: nextID, date: lastDate, level: level, title: title, detail: detail, item: item, raw: raw)
    }
    // consecutive plain text lines (e.g. restic's forget table) become one entry
    func flushPlain() {
        guard !plainBuffer.isEmpty else { return }
        let text = plainBuffer.joined(separator: "\n")
        let title = plainBuffer.first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? ""
        if text.contains("Applying Policy") {
            // restic forget output: one readable line, the table stays available as details
            func count(_ word: String) -> Int {
                plainBuffer.compactMap { l -> Int? in
                    let p = l.trimmingCharacters(in: .whitespaces).split(separator: " ")
                    return p.count >= 3 && p[0] == word && p[2].hasPrefix("snapshot") ? Int(p[1]) : nil
                }.reduce(0, +)
            }
            let kept = count("keep"), removed = count("remove")
            add(entry(.info, L("Old snapshots cleaned up · \(kept) kept, \(removed) removed", "Alte Stände aufgeräumt · \(kept) behalten, \(removed) entfernt"), text, raw: text))
        } else {
            add(entry(.info, title.trimmingCharacters(in: .whitespaces), plainBuffer.count > 1 ? text : "", raw: text))
        }
        plainBuffer = []
    }
    func endRun() { flushPlain(); if let c = current { runs.append(c) }; current = nil }

    for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
        var line = String(rawLine)
        if line.count >= 20, let d = stampFormat.date(from: String(line.prefix(19))) {
            lastDate = d; line = String(line.dropFirst(20))
        }
        // restic writes terminal control sequences (clear line, carriage return) on stderr
        line = line.replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[A-Za-z]", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\r", with: "")
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { continue }

        if trimmed.hasPrefix("{"), let obj = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)) as? [String: Any] {
            flushPlain()
            switch obj["message_type"] as? String {
            case "error":
                let msg = ((obj["error"] as? [String: Any])?["message"] as? String) ?? trimmed
                let item = obj["item"] as? String
                let reason = msg.components(separatedBy: ": ").last ?? msg
                add(entry(.warning, humanizeFileError(msg), reason, item: item, raw: trimmed))   // restic: unreadable files are warnings (exit 3)
            case "summary":
                let files = (obj["total_files_processed"] as? Int) ?? 0
                let added = (obj["data_added"] as? Double) ?? Double((obj["data_added"] as? Int) ?? 0)
                let secs = (obj["total_duration"] as? Double) ?? 0
                let snap = ((obj["snapshot_id"] as? String) ?? "").prefix(8)
                add(entry(.success, L("Snapshot \(snap) saved", "Snapshot \(snap) gespeichert"),
                          L("\(files.formatted()) files · \(ByteCountFormatter.string(fromByteCount: Int64(added), countStyle: .file)) new · \(duration(secs))",
                            "\(files.formatted()) Dateien · \(ByteCountFormatter.string(fromByteCount: Int64(added), countStyle: .file)) neu · \(duration(secs))"), raw: trimmed))
            case "exit_error":
                let code = (obj["code"] as? Int) ?? 1
                let msg = (obj["message"] as? String) ?? ""
                switch code {
                case 3: add(entry(.warning, L("Some files could not be read", "Einige Dateien waren nicht lesbar"), raw: trimmed))
                case 130: add(entry(.info, L("Stopped", "Abgebrochen"), msg, raw: trimmed))
                default: add(entry(.error, L("restic failed (code \(code))", "restic fehlgeschlagen (Code \(code))"), msg, raw: trimmed))
                }
            default:
                add(entry(.info, trimmed, raw: trimmed))
            }
            continue
        }

        // lines written by the backup script
        let parts = trimmed.split(separator: " ", maxSplits: 1).map(String.init)
        let word = parts.first ?? "", rest = parts.count > 1 ? parts[1] : ""
        switch word {
        case "running":
            endRun()
            add(entry(.info, L("Backup started", "Backup gestartet"), raw: trimmed), startsRun: true)
        case "ok":
            flushPlain(); add(entry(.success, L("Backup finished", "Backup abgeschlossen"), raw: trimmed))
        case "warn":
            flushPlain()
            if rest.hasPrefix("icloud:") {
                add(entry(.warning, L("Finished – \(rest.dropFirst(7)) iCloud files skipped", "Fertig – \(rest.dropFirst(7)) iCloud-Dateien übersprungen"), raw: trimmed))
            } else { add(entry(.warning, L("Finished with warnings", "Mit Warnungen abgeschlossen"), describe(rest), raw: trimmed)) }
        case "failed":
            flushPlain(); add(entry(.error, L("Backup failed", "Backup fehlgeschlagen"), describe(rest), raw: trimmed))
        case "skipped":
            endRun()
            add(entry(.info, L("Skipped", "Übersprungen"), describe(rest), raw: trimmed), standalone: true)
        case "icloud":
            flushPlain()
            add(entry(rest.contains("skipped") ? .warning : .info, L("iCloud", "iCloud"), rest, raw: trimmed))
        case "route":
            flushPlain(); add(entry(.info, L("Via \(routeText(rest))", "Über \(routeText(rest))"), raw: trimmed))
        case "mirror":
            // "mirror <id> <ok|running|skipped|failed> <code>" from the runner
            flushPlain()
            let f = rest.split(separator: " ", maxSplits: 2).map(String.init)
            let name = Config.load().mirrors.first { $0.id == f.first }?.displayName ?? (f.first ?? "")
            switch f.count > 1 ? f[1] : "" {
            case "ok": add(entry(.success, L("Mirror \(name): copied", "Spiegel \(name): kopiert"), raw: trimmed))
            case "running": add(entry(.info, L("Mirror \(name): copying …", "Spiegel \(name): kopiere …"), raw: trimmed))
            case "skipped": add(entry(.info, L("Mirror \(name): not reachable, skipped", "Spiegel \(name): nicht erreichbar, übersprungen"), raw: trimmed))
            default: add(entry(.error, L("Mirror \(name): copy failed", "Spiegel \(name): Kopie fehlgeschlagen"), f.count > 2 ? describe(f[2]) : "", raw: trimmed))
            }
        case "auto-exclude":
            flushPlain(); add(entry(.info, L("Skipping \(rest.split(separator: " ").first ?? "0") folders that apps mark as not needed", "Überspringe \(rest.split(separator: " ").first ?? "0") Ordner, die Apps als unnötig markieren"), raw: trimmed))
        case "prune":
            flushPlain(); add(entry(.info, L("Cleaning up old snapshots", "Alte Stände werden aufgeräumt"), raw: trimmed))
        default:
            if trimmed.hasPrefix("signal terminated") { flushPlain(); add(entry(.info, L("Stop requested", "Abbruch angefordert"), raw: trimmed)) }
            else { plainBuffer.append(line) }
        }
    }
    endRun()
    return runs.reversed()   // newest first
}
