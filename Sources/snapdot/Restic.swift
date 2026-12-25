import Foundation

struct ProcessResult { var status: Int32, out: String, err: String }

/// `timeout`: the process is terminated after that many seconds (restic retries unreachable servers for minutes).
@discardableResult
func runSync(_ exe: String, _ args: [String], env: [String: String]? = nil, timeout: Double? = nil) -> ProcessResult {
    let p = Process(), o = Pipe(), e = Pipe()
    p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    if let env { p.environment = env }
    p.standardOutput = o; p.standardError = e
    do { try p.run() } catch { return ProcessResult(status: -1, out: "", err: error.localizedDescription) }
    if let timeout { DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { if p.isRunning { p.terminate() } } }
    let out = o.fileHandleForReading.readDataToEndOfFile(), err = e.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return ProcessResult(status: p.terminationStatus, out: String(decoding: out, as: UTF8.self), err: String(decoding: err, as: UTF8.self))
}

func runDetached(_ exe: String, _ args: [String]) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args; try? p.run()
}

// Keychain items are written with /usr/bin/security so the backup script (which reads them
// with the same tool) can access them without a Keychain prompt.
enum Keychain {
    static func set(_ service: String, _ value: String) -> Bool {
        runSync("/usr/bin/security", ["add-generic-password", "-U", "-a", NSUserName(), "-s", service, "-w", value]).status == 0
    }
    static func get(_ service: String) -> String? {
        let r = runSync("/usr/bin/security", ["find-generic-password", "-s", service, "-w"])
        return r.status == 0 ? r.out.trimmingCharacters(in: .newlines) : nil
    }
    static func has(_ service: String) -> Bool {
        runSync("/usr/bin/security", ["find-generic-password", "-s", service]).status == 0
    }
    static func delete(_ service: String) {
        runSync("/usr/bin/security", ["delete-generic-password", "-s", service])
    }
}

func lastLine(_ s: String, _ fallback: String) -> String { s.split(separator: "\n").last.map(String.init) ?? fallback }

/// Changes the repository password with `restic key passwd`. Returns nil on success, otherwise what went wrong.
/// Order is chosen so no failure can lose access:
///  1. the saved password must open the repository
///  2. the new password is parked in the Keychain as "-repo-pending" before anything changes
///  3. restic adds a key for the new password and removes the old one
///  4. the new password must open the repository
///  5. only then it replaces the saved password; the pending entry is removed
func changeRepoPassword(_ c: Config, to new: String) -> String? {
    guard let bin = resticBin else { return L("restic not found", "restic nicht gefunden") }
    guard case .ok = verifyRepoPassword(c, Keychain.get(repoKey) ?? "") else {
        return L("The saved password does not open the repository, so it cannot be changed here.",
                 "Das gespeicherte Passwort öffnet das Repository nicht, daher kann es hier nicht geändert werden.")
    }
    guard Keychain.set(pendingKey, new) else { return L("Could not write to the Keychain", "Schlüsselbund konnte nicht geschrieben werden") }

    // restic reads the new password from a file; it lives in a private temp folder only while restic runs
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("snapdot-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("new-password")
    do {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        guard FileManager.default.createFile(atPath: file.path, contents: Data(new.utf8), attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteUnknown) }
    } catch { Keychain.delete(pendingKey); return error.localizedDescription }

    let r = runSync(bin, ["key", "passwd", "--new-password-file", file.path], env: resticEnv(c), timeout: 120)
    guard r.status == 0 else { Keychain.delete(pendingKey); return lastLine(r.err, "restic key passwd: exit \(r.status)") }

    guard case .ok = verifyRepoPassword(c, new) else {
        return L("restic reported success, but the new password does not open the repository. It is kept in the Keychain as \(pendingKey).",
                 "restic meldete Erfolg, aber das neue Passwort öffnet das Repository nicht. Es liegt im Schlüsselbund als \(pendingKey).")
    }
    guard Keychain.set(repoKey, new) else {
        return L("The password was changed but could not be saved. It is in the Keychain as \(pendingKey) – copy it to your password manager now.",
                 "Das Passwort wurde geändert, konnte aber nicht gespeichert werden. Es liegt im Schlüsselbund als \(pendingKey) – jetzt in den Passwort-Manager kopieren.")
    }
    Keychain.delete(pendingKey)
    return nil
}

func generatePassword() -> String {
    var bytes = [UInt8](repeating: 0, count: 24)
    _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
    return Data(bytes).base64EncodedString()
}

/// Starts a backup now: the runner skips its "at most every n hours" check when the force file exists.
func triggerBackup() {
    try? FileManager.default.createDirectory(atPath: stateDir, withIntermediateDirectories: true)
    FileManager.default.createFile(atPath: stateDir + "/force", contents: nil)
    runDetached("/bin/launchctl", ["kickstart", "gui/\(getuid())/\(backupLabel)"])
}

let resticBin = ["/opt/homebrew/bin/restic", "/usr/local/bin/restic", "/usr/bin/restic"]
    .first { FileManager.default.isExecutableFile(atPath: $0) }

func resticEnv(_ c: Config) -> [String: String] {
    var e = ProcessInfo.processInfo.environment
    e["RESTIC_REPOSITORY"] = c.repository
    if !c.restUser.isEmpty { e["RESTIC_REST_USERNAME"] = c.restUser }
    if let pw = Keychain.get(restKey) { e["RESTIC_REST_PASSWORD"] = pw }
    e["RESTIC_PASSWORD_COMMAND"] = "/usr/bin/security find-generic-password -s \(repoKey) -w"
    return e
}

enum RepoStatus: Equatable {
    case unknown, checking, missing
    case ok(snapshots: Int, last: Date?)
    case error(String)
}

private struct Snapshot: Decodable { var time: String }

/// Parses restic's RFC 3339 timestamps, which carry up to 9 fractional digits.
func parseResticTime(_ s: String) -> Date? {
    let noFraction = s.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
    return ISO8601DateFormatter().date(from: noFraction)
}

private let unreachable = RepoStatus.error(L("Repository not reachable (no answer within 60 s)", "Repository nicht erreichbar (keine Antwort in 60 s)"))

func checkRepo(_ c: Config) -> RepoStatus {
    guard let bin = resticBin else { return .error(L("restic not found (brew install restic)", "restic nicht gefunden (brew install restic)")) }
    guard c.isSetUp else { return .error(L("No repository set", "Kein Repository eingetragen")) }
    let r = runSync(bin, ["snapshots", "--json", "--no-lock"], env: resticEnv(c), timeout: 60)
    if r.status == 15 { return unreachable }
    if r.status == 0 {
        let snaps = (try? JSONDecoder().decode([Snapshot].self, from: Data(r.out.utf8))) ?? []
        return .ok(snapshots: snaps.count, last: snaps.compactMap { parseResticTime($0.time) }.max())
    }
    if r.err.contains("does not exist") || r.err.contains("Is there a repository") { return .missing }
    let line = r.err.split(separator: "\n").last.map(String.init) ?? "exit \(r.status)"
    return .error(line)
}

/// Checks whether `password` opens the repository, without touching the Keychain.
func verifyRepoPassword(_ c: Config, _ password: String) -> RepoStatus {
    guard let bin = resticBin else { return checkRepo(c) }
    var env = resticEnv(c)
    env["RESTIC_PASSWORD_COMMAND"] = nil
    env["RESTIC_PASSWORD"] = password
    let r = runSync(bin, ["cat", "config", "--no-lock"], env: env, timeout: 30)
    if r.status == 0 { return .ok(snapshots: 0, last: nil) }
    if r.err.contains("does not exist") || r.err.contains("Is there a repository") { return .missing }
    if r.err.contains("wrong password") || r.err.contains("no key found") {
        return .error(L("this password does not open the repository. The saved password was kept.",
                        "dieses Passwort öffnet das Repository nicht. Das gespeicherte Passwort bleibt."))
    }
    return .error(L("the repository could not be reached to check the password. The saved password was kept.",
                    "das Repository war nicht erreichbar, um das Passwort zu prüfen. Das gespeicherte Passwort bleibt."))
}

func initRepo(_ c: Config) -> RepoStatus {
    guard let bin = resticBin else { return checkRepo(c) }
    let r = runSync(bin, ["init"], env: resticEnv(c), timeout: 60)
    return r.status == 0 ? checkRepo(c) : .error(r.err.split(separator: "\n").last.map(String.init) ?? "exit \(r.status)")
}

// MARK: Search and restore

struct FoundFile: Identifiable, Hashable {
    var path: String, size: Int64, modified: Date?, snapshot: String
    var id: String { snapshot + ":" + path }
    var name: String { (path as NSString).lastPathComponent }
    var folder: String { (path as NSString).deletingLastPathComponent }
}

private struct FindResult: Decodable {
    struct Match: Decodable { var path: String; var type: String?; var size: Int64?; var mtime: String? }
    var matches: [Match]?
    var snapshot: String?
}

/// Files in the latest snapshot whose name contains `query` (case-insensitive).
func findFiles(_ c: Config, _ query: String) -> Result<[FoundFile], ResticError> {
    guard let bin = resticBin else { return .failure(ResticError(L("restic not found", "restic nicht gefunden"))) }
    let r = runSync(bin, ["find", "--json", "--ignore-case", "--snapshot", "latest", "--no-lock", "*\(query)*"], env: resticEnv(c), timeout: 180)
    guard r.status == 0 else {
        if r.err.contains("no snapshot") || r.err.contains("no matching ID") {
            return .failure(ResticError(L("There is no finished backup to search yet.", "Es gibt noch kein fertiges Backup zum Durchsuchen.")))
        }
        return .failure(ResticError(lastLine(r.err, "restic find: exit \(r.status)")))
    }
    let results = (try? JSONDecoder().decode([FindResult].self, from: Data(r.out.utf8))) ?? []
    var files: [FoundFile] = []
    for res in results {
        for m in res.matches ?? [] where m.type == nil || m.type == "file" {
            files.append(FoundFile(path: m.path, size: m.size ?? 0, modified: m.mtime.flatMap(parseResticTime), snapshot: res.snapshot ?? "latest"))
        }
    }
    return .success(files)
}

struct ResticError: Error { var message: String; init(_ m: String) { message = m } }

/// Restores one file into ~/Downloads/Restored (Snapdot)/<timestamp>/ and returns the restored file.
func restoreFile(_ c: Config, _ f: FoundFile, into base: String = home + "/Downloads/Restored (Snapdot)") -> Result<URL, ResticError> {
    guard let bin = resticBin else { return .failure(ResticError(L("restic not found", "restic nicht gefunden"))) }
    let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
    let target = URL(fileURLWithPath: base + "/" + stamp)
    let r = runSync(bin, ["restore", f.snapshot, "--target", target.path, "--include", f.path], env: resticEnv(c), timeout: 3600)
    guard r.status == 0 else { return .failure(ResticError(lastLine(r.err, "restic restore: exit \(r.status)"))) }
    return .success(target.appendingPathComponent(f.path))
}

// MARK: iCloud Drive

/// Backed-up folders inside iCloud Drive (only those can contain cloud-only files).
func icloudPaths(_ c: Config) -> [String] {
    c.paths.map { ($0 as NSString).expandingTildeInPath }.filter { $0.hasPrefix(home + "/Library/Mobile Documents/") }
}

/// Asks iCloud to download every file under `paths` that exists only in the cloud.
/// Uses the official API; reading such a file from a background job fails with "resource deadlock avoided".
/// Returns how many downloads were requested.
@discardableResult
func requestICloudDownloads(_ paths: [String]) -> Int {
    var requested = 0
    let keys: [URLResourceKey] = [.ubiquitousItemDownloadingStatusKey, .isRegularFileKey]
    for p in paths {
        guard let it = FileManager.default.enumerator(at: URL(fileURLWithPath: p), includingPropertiesForKeys: keys) else { continue }
        for case let url as URL in it {
            guard let v = try? url.resourceValues(forKeys: Set(keys)), v.isRegularFile == true,
                  let s = v.ubiquitousItemDownloadingStatus, s != .current else { continue }
            if (try? FileManager.default.startDownloadingUbiquitousItem(at: url)) != nil { requested += 1 }
        }
    }
    return requested
}
