import Foundation

// Launch agents for the menu bar app and the backup runner.
// Homebrew can manage only one service per formula, so the app writes both itself.

private let agentsDir = home + "/Library/LaunchAgents"
private func label(_ job: String) -> String { "io.github.melihsd.snapdot.\(job)" }

/// Directory of the running binary. For a Homebrew install the versioned Cellar path is replaced by the
/// stable opt path, so the agents keep working after `brew upgrade`.
func installDir() -> String {
    let exe = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent().path
    if let r = exe.range(of: #"/Cellar/snapdot/[^/]+/"#, options: .regularExpression) {
        return exe.replacingCharacters(in: r, with: "/opt/snapdot/")
    }
    return exe
}

private func plist(_ job: String, _ args: [String], _ extra: String) -> String {
    let argXML = args.map { "<string>\($0)</string>" }.joined()
    return """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
      <key>Label</key><string>\(label(job))</string>
      <key>ProgramArguments</key><array>\(argXML)</array>
    \(extra)
    </dict>
    </plist>

    """
}

/// Writes both agents and loads them. Already loaded jobs are kept (a running backup is never stopped);
/// the menu bar app is restarted to pick up a new binary.
func installAgents() -> Int32 {
    let dir = installDir()
    // inside Snapdot.app the runner lives in Contents/Resources, otherwise next to the binary
    // built by string, not standardizingPath: that would resolve Homebrew's stable opt link to the versioned Cellar path
    let bundled = dir.hasSuffix("/Contents/MacOS") ? String(dir.dropLast("MacOS".count)) + "Resources/snapdot-backup" : nil
    let runner = [bundled, dir + "/snapdot-backup"].compactMap { $0 }.first { FileManager.default.isExecutableFile(atPath: $0) }
    guard let runner else { print("snapdot-backup not found next to snapdot in \(dir)"); return 1 }
    try? FileManager.default.createDirectory(atPath: agentsDir, withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(atPath: confDir, withIntermediateDirectories: true)
    let jobs = [
        ("backup", plist("backup", ["/bin/zsh", runner], """
          <key>StartInterval</key><integer>1800</integer>
          <key>RunAtLoad</key><true/>
          <key>LowPriorityIO</key><true/>
          <key>Nice</key><integer>10</integer>
          <key>StandardOutPath</key><string>\(logPath)</string>
          <key>StandardErrorPath</key><string>\(logPath)</string>
        """)),
        ("menubar", plist("menubar", [dir + "/snapdot"], """
          <key>RunAtLoad</key><true/>
          <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
          <key>ProcessType</key><string>Interactive</string>
        """)),
    ]
    let domain = "gui/\(getuid())"
    for (job, content) in jobs {
        let path = "\(agentsDir)/\(label(job)).plist"
        let old = try? String(contentsOfFile: path, encoding: .utf8)
        do { try content.write(toFile: path, atomically: true, encoding: .utf8) } catch { print("Could not write \(path): \(error)"); return 1 }
        let loaded = runSync("/bin/launchctl", ["print", "\(domain)/\(label(job))"]).status == 0
        if loaded && old != content {
            // the binary moved (e.g. switched to Homebrew): reload with the new paths
            runSync("/bin/launchctl", ["bootout", "\(domain)/\(label(job))"])
            Thread.sleep(forTimeInterval: 1)
            runSync("/bin/launchctl", ["bootstrap", domain, path])
        } else if loaded {
            if job == "menubar" { runSync("/bin/launchctl", ["kickstart", "-k", "\(domain)/\(label(job))"]) }
        } else {
            runSync("/bin/launchctl", ["bootstrap", domain, path])
        }
    }
    print(L("Snapdot is running. Click the LED bar in the menu bar → Settings to connect your repository.",
            "Snapdot läuft. Klick auf die LED-Leiste in der Menüleiste → Einstellungen, um dein Repository zu verbinden."))
    return 0
}

func uninstallAgents() -> Int32 {
    for job in ["backup", "menubar"] {
        runSync("/bin/launchctl", ["bootout", "gui/\(getuid())/\(label(job))"])
        try? FileManager.default.removeItem(atPath: "\(agentsDir)/\(label(job)).plist")
    }
    print(L("Snapdot's background jobs are removed. Settings stay in \(confDir), passwords in the Keychain (snapdot-repo, snapdot-rest).",
            "Snapdots Hintergrundjobs sind entfernt. Einstellungen bleiben in \(confDir), Passwörter im Schlüsselbund (snapdot-repo, snapdot-rest)."))
    return 0
}
