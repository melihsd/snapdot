import Foundation

let home = NSHomeDirectory()
let confDir = home + "/.config/snapdot"
let stateDir = home + "/.local/state/snapdot"
let logPath = home + "/Library/Logs/snapdot.log"
let backupLabel = "io.github.melihsd.snapdot.backup"
let appVersion = "0.7.1"
let projectURL = URL(string: "https://github.com/melihsd/snapdot")!
// Keychain services. The prefix is only changed by the self-test, so it never touches the real entries.
var keyPrefix = "snapdot"
var repoKey: String { keyPrefix + "-repo" }          // repository password
var restKey: String { keyPrefix + "-rest" }          // REST server password
var pendingKey: String { keyPrefix + "-repo-pending" } // new password while a change is in progress
func mirrorRepoKey(_ id: String) -> String { keyPrefix + "-mirror-" + id + "-repo" }   // a mirror's repository password
func mirrorRestKey(_ id: String) -> String { keyPrefix + "-mirror-" + id + "-rest" }   // a mirror's server password

let isGerman = Locale.preferredLanguages.first?.hasPrefix("de") ?? false
func L(_ en: String, _ de: String) -> String { isGerman ? de : en }

/// Settings shared with the backup script: config.env (sourced by zsh), paths, excludes.
struct Config: Equatable {
    var repository = "", restUser = ""
    var name = ""                  // display name of the server, e.g. "Home server"; empty = show the address
    var alternates: [String] = []   // other addresses of the same repository, tried in order after `repository`
    var minHours = 20, keepDaily = 7, keepWeekly = 4, keepMonthly = 12
    var icloudDownload = true   // download iCloud files that exist only in the cloud before backing them up
    var onBattery = true        // also back up on battery (above 20 %)
    var paths: [String] = []
    var excludes = ""
    var mirrors: [Mirror] = []     // further servers that receive copies of every snapshot
    var excludeSetIDs = ["mac", "dev"]   // built-in exclude sets that are switched on

    var isSetUp: Bool { !repository.isEmpty }

    static func load() -> Config {
        var c = Config()
        let env = parseEnv(read(confDir + "/config.env"))
        c.repository = env["RESTIC_REPOSITORY"] ?? ""
        c.alternates = (env["RESTIC_REPOSITORY_ALTERNATES"] ?? "").split(separator: "|").map(String.init).filter { !$0.isEmpty }
        c.restUser = env["RESTIC_REST_USERNAME"] ?? ""
        c.name = env["SERVER_NAME"] ?? ""
        c.minHours = Int(env["MIN_HOURS"] ?? "") ?? c.minHours
        c.keepDaily = Int(env["KEEP_DAILY"] ?? "") ?? c.keepDaily
        c.keepWeekly = Int(env["KEEP_WEEKLY"] ?? "") ?? c.keepWeekly
        c.keepMonthly = Int(env["KEEP_MONTHLY"] ?? "") ?? c.keepMonthly
        c.icloudDownload = env["ICLOUD_DOWNLOAD"].map { $0 != "0" } ?? c.icloudDownload
        c.onBattery = env["ALLOW_BATTERY"].map { $0 != "0" } ?? c.onBattery
        c.paths = read(confDir + "/paths").split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        c.excludes = read(confDir + "/excludes")
        c.mirrors = read(confDir + "/mirrors").split(separator: "\n").compactMap(Mirror.init(line:))
        if let ids = env["EXCLUDE_SETS"] {
            c.excludeSetIDs = ids.split(separator: ",").map(String.init)
        } else if !c.excludes.isEmpty {
            (c.excludeSetIDs, c.excludes) = migrateExcludes(c.excludes)   // settings from before the switches existed
        }
        return c
    }

    func save() throws {
        try FileManager.default.createDirectory(atPath: confDir, withIntermediateDirectories: true)
        let env = """
        # Written by snapdot. Sourced by snapdot-backup.
        RESTIC_REPOSITORY=\(shellQuote(repository))
        RESTIC_REPOSITORY_ALTERNATES=\(shellQuote(alternates.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: "|")))
        RESTIC_REST_USERNAME=\(shellQuote(restUser))
        SERVER_NAME=\(shellQuote(name))
        MIN_HOURS=\(minHours)
        KEEP_DAILY=\(keepDaily)
        KEEP_WEEKLY=\(keepWeekly)
        KEEP_MONTHLY=\(keepMonthly)
        ICLOUD_DOWNLOAD=\(icloudDownload ? 1 : 0)
        ALLOW_BATTERY=\(onBattery ? 1 : 0)
        EXCLUDE_SETS=\(excludeSetIDs.joined(separator: ","))

        """
        try env.write(toFile: confDir + "/config.env", atomically: true, encoding: .utf8)
        try (paths.joined(separator: "\n") + "\n").write(toFile: confDir + "/paths", atomically: true, encoding: .utf8)
        try excludes.write(toFile: confDir + "/excludes", atomically: true, encoding: .utf8)
        try mirrors.map(\.line).joined(separator: "\n").appending(mirrors.isEmpty ? "" : "\n")
            .write(toFile: confDir + "/mirrors", atomically: true, encoding: .utf8)
        // the runner passes this file to restic next to the own patterns
        let builtin = excludeSets.filter { excludeSetIDs.contains($0.id) }.flatMap(\.patterns)
        try ("# Written by Snapdot from the switches in Settings → Folders. Edit your own patterns in \"excludes\".\n"
             + builtin.joined(separator: "\n") + "\n").write(toFile: confDir + "/excludes-builtin", atomically: true, encoding: .utf8)
    }

    /// Repository location for display, without credentials.
    var displayName: String { name.trimmingCharacters(in: .whitespaces).isEmpty ? target : name }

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

// MARK: Built-in exclude sets

struct ExcludeSet: Identifiable {
    let id: String, title: String, detail: String, patterns: [String]
}

let excludeSets: [ExcludeSet] = [
    ExcludeSet(id: "mac", title: L("macOS system files", "macOS-Systemdateien"),
               detail: L("Caches, Trash, .DS_Store, Spotlight index, Photos thumbnails", "Caches, Papierkorb, .DS_Store, Spotlight-Index, Fotos-Vorschaubilder"),
               patterns: [".DS_Store", "._*", ".Spotlight-V100", ".fseventsd", ".Trashes", ".TemporaryItems", ".DocumentRevisions-V100",
                          "$HOME/.Trash", "$HOME/Library/Caches",
                          "*.photoslibrary/resources/derivatives", "*.photoslibrary/resources/caches"]),
    ExcludeSet(id: "dev", title: L("Developer files", "Entwickler-Dateien"),
               detail: L("node_modules, virtual environments, build caches, Xcode DerivedData", "node_modules, virtuelle Umgebungen, Build-Caches, Xcode DerivedData"),
               patterns: ["node_modules", ".venv", "venv", "__pycache__", ".next", ".nuxt", ".svelte-kit", ".turbo", ".parcel-cache",
                          ".gradle", ".build", ".pnpm-store", "$HOME/.npm", "$HOME/.cache",
                          "$HOME/Library/Developer/Xcode/DerivedData", "$HOME/Library/Developer/CoreSimulator"]),
    ExcludeSet(id: "audio", title: L("Audio analysis files", "Audio-Analysedateien"),
               detail: L("Ableton .asd files – Live recreates them automatically", "Ableton-.asd-Dateien – Live erzeugt sie automatisch neu"),
               patterns: ["*.asd"]),
]

/// Turns on every set that shares a pattern with the old free-text excludes and drops those lines from it.
func migrateExcludes(_ custom: String) -> (ids: [String], custom: String) {
    let lines = custom.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
    let ids = excludeSets.filter { set in set.patterns.contains { lines.contains($0) } }.map(\.id)
    let covered = Set(excludeSets.filter { ids.contains($0.id) }.flatMap(\.patterns))
    let rest = lines.filter { !$0.isEmpty && !covered.contains($0) }
    return (ids, rest.isEmpty ? "" : rest.joined(separator: "\n") + "\n")
}

// MARK: Mirrors

/// A further server that receives a copy of every snapshot after the backup to the main server.
/// Stored one per line in ~/.config/snapdot/mirrors as "id|name|repository|server user" (read by the runner).
struct Mirror: Identifiable, Equatable {
    var id: String
    var name = ""
    var repository = ""
    var restUser = ""

    init(id: String = String(UUID().uuidString.prefix(8)).lowercased()) { self.id = id }

    init?(line: Substring) {
        let p = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard p.count >= 3, !p[0].isEmpty else { return nil }
        id = p[0]; name = p[1]; repository = p[2]; restUser = p.count > 3 ? p[3] : ""
    }

    // "|" separates the fields, so it is dropped from the values
    var line: String { [id, name, repository, restUser].map { $0.replacingOccurrences(of: "|", with: "") }.joined(separator: "|") }

    var displayName: String {
        if !name.trimmingCharacters(in: .whitespaces).isEmpty { return name }
        var c = Config(); c.repository = repository
        return repository.isEmpty ? L("New mirror", "Neuer Spiegel") : c.target
    }
}
