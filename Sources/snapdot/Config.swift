import Foundation

let home = NSHomeDirectory()
let confDir = home + "/.config/snapdot"
let stateDir = home + "/.local/state/snapdot"
let logPath = home + "/Library/Logs/snapdot.log"
let backupLabel = "io.github.melihsd.snapdot.backup"
let appVersion = "0.3.0"
let projectURL = URL(string: "https://github.com/melihsd/snapdot")!
// Keychain services. The prefix is only changed by the self-test, so it never touches the real entries.
var keyPrefix = "snapdot"
var repoKey: String { keyPrefix + "-repo" }          // repository password
var restKey: String { keyPrefix + "-rest" }          // REST server password
var pendingKey: String { keyPrefix + "-repo-pending" } // new password while a change is in progress

let isGerman = Locale.preferredLanguages.first?.hasPrefix("de") ?? false
func L(_ en: String, _ de: String) -> String { isGerman ? de : en }

/// Settings shared with the backup script: config.env (sourced by zsh), paths, excludes.
struct Config: Equatable {
    var repository = "", restUser = ""
    var minHours = 20, keepDaily = 7, keepWeekly = 4, keepMonthly = 12
    var icloudDownload = true   // download iCloud files that exist only in the cloud before backing them up
    var onBattery = true        // also back up on battery (above 20 %)
    var paths: [String] = []
    var excludes = ""

    var isSetUp: Bool { !repository.isEmpty }

    static func load() -> Config {
        var c = Config()
        let env = parseEnv(read(confDir + "/config.env"))
        c.repository = env["RESTIC_REPOSITORY"] ?? ""
        c.restUser = env["RESTIC_REST_USERNAME"] ?? ""
        c.minHours = Int(env["MIN_HOURS"] ?? "") ?? c.minHours
        c.keepDaily = Int(env["KEEP_DAILY"] ?? "") ?? c.keepDaily
        c.keepWeekly = Int(env["KEEP_WEEKLY"] ?? "") ?? c.keepWeekly
        c.keepMonthly = Int(env["KEEP_MONTHLY"] ?? "") ?? c.keepMonthly
        c.icloudDownload = env["ICLOUD_DOWNLOAD"].map { $0 != "0" } ?? c.icloudDownload
        c.onBattery = env["ALLOW_BATTERY"].map { $0 != "0" } ?? c.onBattery
        c.paths = read(confDir + "/paths").split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        c.excludes = read(confDir + "/excludes")
        return c
    }

    func save() throws {
        try FileManager.default.createDirectory(atPath: confDir, withIntermediateDirectories: true)
        let env = """
        # Written by snapdot. Sourced by snapdot-backup.
        RESTIC_REPOSITORY=\(shellQuote(repository))
        RESTIC_REST_USERNAME=\(shellQuote(restUser))
        MIN_HOURS=\(minHours)
        KEEP_DAILY=\(keepDaily)
        KEEP_WEEKLY=\(keepWeekly)
        KEEP_MONTHLY=\(keepMonthly)
        ICLOUD_DOWNLOAD=\(icloudDownload ? 1 : 0)
        ALLOW_BATTERY=\(onBattery ? 1 : 0)

        """
        try env.write(toFile: confDir + "/config.env", atomically: true, encoding: .utf8)
        try (paths.joined(separator: "\n") + "\n").write(toFile: confDir + "/paths", atomically: true, encoding: .utf8)
        try excludes.write(toFile: confDir + "/excludes", atomically: true, encoding: .utf8)
    }

    /// Repository location for display, without credentials.
    var target: String {
        guard !repository.isEmpty else { return "–" }
        let raw = repository.hasPrefix("rest:") ? String(repository.dropFirst(5)) : repository
        if let u = URL(string: raw), let host = u.host { return host + (u.port.map { ":\($0)" } ?? "") + u.path }
        return raw
    }
}

func read(_ path: String) -> String { (try? String(contentsOfFile: path, encoding: .utf8)) ?? "" }

func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

func parseEnv(_ text: String) -> [String: String] {
    var out: [String: String] = [:]
    for line in text.split(separator: "\n") {
        let l = line.trimmingCharacters(in: .whitespaces)
        guard !l.hasPrefix("#"), let eq = l.firstIndex(of: "=") else { continue }
        var v = String(l[l.index(after: eq)...])
        if v.count >= 2, v.hasPrefix("'"), v.hasSuffix("'") {
            v = String(v.dropFirst().dropLast()).replacingOccurrences(of: "'\\''", with: "'")
        } else if v.count >= 2, v.hasPrefix("\""), v.hasSuffix("\"") {
            v = String(v.dropFirst().dropLast())
        }
        out[String(l[..<eq])] = v
    }
    return out
}
