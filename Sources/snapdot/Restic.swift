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
    e["RESTIC_REPOSITORY"] = activeRepository(c)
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
    // with several addresses, say plainly that none answers instead of showing the first one's error
    let candidates = [c.repository] + c.alternates
    if candidates.count > 1, !candidates.contains(where: { reachable($0) }) {
        return .error(L("No address answers right now – tried ", "Gerade antwortet keine Adresse – probiert: ") + candidates.map(routeText).joined(separator: ", "))
    }
    return snapshotStatus(bin, env: resticEnv(c))
}

/// Snapshot count and latest time of the repository the environment points to.
func snapshotStatus(_ bin: String, env: [String: String]) -> RepoStatus {
    let r = runSync(bin, ["snapshots", "--json", "--no-lock"], env: env, timeout: 60)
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
    guard resticBin != nil else { return checkRepo(c) }
    return verifyPassword(env: resticEnv(c), password)
}

/// Whether `password` opens the repository in `env`; never touches the Keychain.
func verifyPassword(env base: [String: String], _ password: String) -> RepoStatus {
    guard let bin = resticBin else { return .error(L("restic not found", "restic nicht gefunden")) }
    var env = base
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

// MARK: Browse and restore

struct ResticError: Error { var message: String; init(_ m: String) { message = m } }

struct SnapshotInfo: Identifiable, Hashable {
    var id: String, time: Date?, paths: [String]
    var shortID: String { String(id.prefix(8)) }
}

private struct SnapshotJSON: Decodable { var id: String; var time: String; var paths: [String]? }

/// All snapshots, newest first.
func listSnapshots(_ c: Config) -> Result<[SnapshotInfo], ResticError> {
    guard let bin = resticBin else { return .failure(ResticError(L("restic not found", "restic nicht gefunden"))) }
    let r = runSync(bin, ["snapshots", "--json", "--no-lock"], env: resticEnv(c), timeout: 60)
    guard r.status == 0 else { return .failure(ResticError(lastLine(r.err, "restic snapshots: exit \(r.status)"))) }
    let snaps = ((try? JSONDecoder().decode([SnapshotJSON].self, from: Data(r.out.utf8))) ?? [])
        .map { SnapshotInfo(id: $0.id, time: parseResticTime($0.time), paths: $0.paths ?? []) }
    return .success(snaps.sorted { ($0.time ?? .distantPast) > ($1.time ?? .distantPast) })
}

/// A file or folder inside a snapshot.
struct BackupItem: Identifiable, Hashable {
    var path: String, isDir: Bool, size: Int64, modified: Date?
    var id: String { path }
    var name: String { (path as NSString).lastPathComponent }
    var folder: String { (path as NSString).deletingLastPathComponent }
}

private struct NodeJSON: Decodable { var name: String?; var type: String?; var path: String?; var size: Int64?; var mtime: String? }

private func item(_ n: NodeJSON) -> BackupItem? {
    guard let p = n.path, let t = n.type, t == "dir" || t == "file" else { return nil }
    return BackupItem(path: p, isDir: t == "dir", size: n.size ?? 0, modified: n.mtime.flatMap(parseResticTime))
}

/// The direct contents of one folder in a snapshot (restic ls lists a single level for a given folder),
/// folders first, then by name.
func listFolder(_ c: Config, snapshot: String, _ dir: String) -> Result<[BackupItem], ResticError> {
    guard let bin = resticBin else { return .failure(ResticError(L("restic not found", "restic nicht gefunden"))) }
    let r = runSync(bin, ["ls", "--json", "--no-lock", snapshot, dir], env: resticEnv(c), timeout: 120)
    guard r.status == 0 else { return .failure(ResticError(lastLine(r.err, "restic ls: exit \(r.status)"))) }
    let items = r.out.split(separator: "\n").compactMap { line -> BackupItem? in
        guard let n = try? JSONDecoder().decode(NodeJSON.self, from: Data(line.utf8)), let it = item(n), it.folder == dir else { return nil }
        return it
    }
    return .success(items.sorted { $0.isDir != $1.isDir ? $0.isDir : $0.name.localizedStandardCompare($1.name) == .orderedAscending })
}

private struct FindResult: Decodable { var matches: [NodeJSON]? }

/// Files and folders in a snapshot whose name contains `query` (case-insensitive).
func findFiles(_ c: Config, snapshot: String, _ query: String) -> Result<[BackupItem], ResticError> {
    guard let bin = resticBin else { return .failure(ResticError(L("restic not found", "restic nicht gefunden"))) }
    let r = runSync(bin, ["find", "--json", "--ignore-case", "--snapshot", snapshot, "--no-lock", "*\(query)*"], env: resticEnv(c), timeout: 180)
    guard r.status == 0 else { return .failure(ResticError(lastLine(r.err, "restic find: exit \(r.status)"))) }
    let results = (try? JSONDecoder().decode([FindResult].self, from: Data(r.out.utf8))) ?? []
    return .success(results.flatMap { ($0.matches ?? []).compactMap(item) })
}

/// restic include patterns are globs: escape names that contain glob characters.
private func globEscape(_ s: String) -> String {
    s.replacingOccurrences(of: #"([\\\[\]*?])"#, with: #"\\$1"#, options: .regularExpression)
}

/// Restores the given files and folders directly into `target` (not under their full original path).
/// Existing files are never overwritten: if a name already exists there, everything goes into a new
/// subfolder "Restored <time>". Returns the folder that now holds the restored items.
func restoreItems(_ c: Config, snapshot: String, paths: [String], to target: URL) -> Result<URL, ResticError> {
    guard let bin = resticBin else { return .failure(ResticError(L("restic not found", "restic nicht gefunden"))) }
    var dest = target
    let names = paths.map { ($0 as NSString).lastPathComponent }
    if names.contains(where: { FileManager.default.fileExists(atPath: target.appendingPathComponent($0).path) }) {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH-mm"
        dest = target.appendingPathComponent(L("Restored ", "Wiederhergestellt ") + f.string(from: Date()))
    }
    // one restore per parent folder, with that folder as the restore root ("snapshot:folder")
    for (parent, group) in Dictionary(grouping: paths, by: { ($0 as NSString).deletingLastPathComponent }) {
        var args = ["restore", "\(snapshot):\(parent)", "--target", dest.path]
        for p in group { args += ["--include", "/" + globEscape((p as NSString).lastPathComponent)] }
        let r = runSync(bin, args, env: resticEnv(c), timeout: 6 * 3600)
        guard r.status == 0 else { return .failure(ResticError(lastLine(r.err, "restic restore: exit \(r.status)"))) }
    }
    return .success(dest)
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

// MARK: Several addresses for one repository

/// Base URL of a rest: repository ("rest:https://host:8000/user/" → "https://host:8000/"), nil for other backends.
func restBase(_ repo: String) -> URL? {
    guard repo.hasPrefix("rest:"), let u = URL(string: String(repo.dropFirst(5))), let scheme = u.scheme, let host = u.host else { return nil }
    return URL(string: "\(scheme)://\(host)\(u.port.map { ":\($0)" } ?? "")/")
}

/// True when something answers at the address (any HTTP status, a 401 included). Non-rest backends count as reachable.
func reachable(_ repo: String, timeout: Double = 3) -> Bool {
    guard let base = restBase(repo) else { return true }
    var req = URLRequest(url: base, timeoutInterval: timeout); req.httpMethod = "HEAD"
    let done = DispatchSemaphore(value: 0)
    var ok = false
    var reason = "no reply within \(Int(timeout)) s"
    URLSession.shared.dataTask(with: req) { _, resp, err in
        ok = resp != nil
        if let err { reason = err.localizedDescription }
        done.signal()
    }.resume()
    _ = done.wait(timeout: .now() + timeout + 1)
    if !ok {   // why an address failed, for troubleshooting
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(base.absoluteString) does not answer: \(reason)\n"
        let file = stateDir + "/reachability.log"
        // starts over at ~100 KB so it never grows without bound
        let size = (try? FileManager.default.attributesOfItem(atPath: file)[.size] as? Int) ?? 0
        if size < 100_000, let h = FileHandle(forWritingAtPath: file) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { try? line.write(toFile: file, atomically: true, encoding: .utf8) }
    }
    return ok
}

private let routeLock = NSLock()
private var routeCache: (key: [String], repo: String, at: Date)?

/// The first address of the repository that answers, checked in order and remembered for a minute.
/// Falls back to the main address when none answers, so errors name the address people expect.
func activeRepository(_ c: Config) -> String {
    let candidates = [c.repository] + c.alternates
    guard candidates.count > 1 else { return c.repository }
    routeLock.lock(); defer { routeLock.unlock() }
    if let r = routeCache, r.key == candidates, Date().timeIntervalSince(r.at) < 60 { return r.repo }
    let repo = candidates.first { reachable($0) } ?? c.repository
    routeCache = (candidates, repo, Date())
    return repo
}

/// How an address is reached: home network, Tailscale or the internet.
func routeLabel(_ repo: String) -> String {
    let raw = repo.hasPrefix("rest:") ? String(repo.dropFirst(5)) : repo
    guard let host = URL(string: raw)?.host?.lowercased() else { return L("Local", "Lokal") }
    if host.hasSuffix(".ts.net") { return "Tailscale" }
    let octets = host.split(separator: ".").compactMap { Int($0) }
    if octets.count == 4 {
        let (a, b) = (octets[0], octets[1])
        if a == 100 && (64...127).contains(b) { return "Tailscale" }
        if a == 10 || a == 127 || (a == 192 && b == 168) || (a == 172 && (16...31).contains(b)) { return "LAN" }
        return L("Internet", "Internet")
    }
    if host == "localhost" || [".local", ".lan", ".home.arpa", ".internal", ".home"].contains(where: host.hasSuffix) { return "LAN" }
    return L("Internet", "Internet")
}

/// "LAN · 10.0.0.3:8000" for display.
func routeText(_ repo: String) -> String {
    let raw = repo.hasPrefix("rest:") ? String(repo.dropFirst(5)) : repo
    let u = URL(string: raw)
    let where_ = u?.host.map { $0 + (u?.port.map { ":\($0)" } ?? "") } ?? raw
    return "\(routeLabel(repo)) · \(where_)"
}

/// Repository path of a rest: address, normalised ("rest:https://host/macbook" → "/macbook/"), nil for other backends.
func repoPath(_ repo: String) -> String? {
    guard repo.hasPrefix("rest:"), let u = URL(string: String(repo.dropFirst(5))), u.host != nil else { return nil }
    let p = u.path.isEmpty ? "/" : u.path
    return p.hasSuffix("/") ? p : p + "/"
}

// MARK: Mirrors

/// "rest:https://host/path/" with the login built in ("rest:https://user:pass@host/path/"). Copying talks to two
/// servers at once, and restic's RESTIC_REST_USERNAME/PASSWORD can only hold one login.
func withLogin(_ repo: String, user: String, password: String?) -> String {
    guard repo.hasPrefix("rest:"), !user.isEmpty, let password,
          var parts = URLComponents(string: String(repo.dropFirst(5))) else { return repo }
    parts.percentEncodedUser = user.addingPercentEncoding(withAllowedCharacters: .urlUserAllowed)
    parts.percentEncodedPassword = password.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
    return "rest:" + (parts.string ?? String(repo.dropFirst(5)))
}

/// Environment for restic commands against a mirror.
func mirrorEnv(_ m: Mirror) -> [String: String] {
    var e = ProcessInfo.processInfo.environment
    e["RESTIC_REPOSITORY"] = withLogin(m.repository, user: m.restUser, password: Keychain.get(mirrorRestKey(m.id)))
    e["RESTIC_REST_USERNAME"] = nil; e["RESTIC_REST_PASSWORD"] = nil
    e["RESTIC_PASSWORD_COMMAND"] = "/usr/bin/security find-generic-password -s \(mirrorRepoKey(m.id)) -w"
    return e
}

func checkMirror(_ m: Mirror) -> RepoStatus {
    guard let bin = resticBin else { return .error(L("restic not found", "restic nicht gefunden")) }
    guard !m.repository.isEmpty else { return .error(L("No address set", "Keine Adresse eingetragen")) }
    guard reachable(m.repository) else { return .error(L("Does not answer right now", "Antwortet gerade nicht")) }
    return snapshotStatus(bin, env: mirrorEnv(m))
}

/// Creates the mirror's repository with the main repository's chunker settings, so copies deduplicate.
func initMirror(_ c: Config, _ m: Mirror) -> RepoStatus {
    guard let bin = resticBin else { return checkMirror(m) }
    var env = mirrorEnv(m)
    env["RESTIC_FROM_REPOSITORY"] = withLogin(activeRepository(c), user: c.restUser, password: Keychain.get(restKey))
    env["RESTIC_FROM_PASSWORD_COMMAND"] = "/usr/bin/security find-generic-password -s \(repoKey) -w"
    let r = runSync(bin, ["init", "--copy-chunker-params"], env: env, timeout: 120)
    return r.status == 0 ? checkMirror(m) : .error(lastLine(r.err, "restic init: exit \(r.status)"))
}
