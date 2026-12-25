import Foundation

struct ProcessResult { var status: Int32, out: String, err: String }

@discardableResult
func runSync(_ exe: String, _ args: [String], env: [String: String]? = nil) -> ProcessResult {
    let p = Process(), o = Pipe(), e = Pipe()
    p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    if let env { p.environment = env }
    p.standardOutput = o; p.standardError = e
    do { try p.run() } catch { return ProcessResult(status: -1, out: "", err: error.localizedDescription) }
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

func checkRepo(_ c: Config) -> RepoStatus {
    guard let bin = resticBin else { return .error(L("restic not found (brew install restic)", "restic nicht gefunden (brew install restic)")) }
    guard c.isSetUp else { return .error(L("No repository set", "Kein Repository eingetragen")) }
    let r = runSync(bin, ["snapshots", "--json", "--no-lock"], env: resticEnv(c))
    if r.status == 0 {
        let snaps = (try? JSONDecoder().decode([Snapshot].self, from: Data(r.out.utf8))) ?? []
        return .ok(snapshots: snaps.count, last: snaps.compactMap { parseResticTime($0.time) }.max())
    }
    if r.err.contains("does not exist") || r.err.contains("Is there a repository") { return .missing }
    let line = r.err.split(separator: "\n").last.map(String.init) ?? "exit \(r.status)"
    return .error(line)
}

func initRepo(_ c: Config) -> RepoStatus {
    guard let bin = resticBin else { return checkRepo(c) }
    let r = runSync(bin, ["init"], env: resticEnv(c))
    return r.status == 0 ? checkRepo(c) : .error(r.err.split(separator: "\n").last.map(String.init) ?? "exit \(r.status)")
}
