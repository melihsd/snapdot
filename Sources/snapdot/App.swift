import AppKit

func menuItem(_ title: String, _ symbol: String, _ action: Selector, _ target: AnyObject, key: String = "") -> NSMenuItem {
    let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
    i.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
    i.target = target
    return i
}

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let header = HeaderView()
    let settings = SettingsWindow()
    var model = Model(), config = Config.load()
    var lastRead = 0.0, drawnStatic = false, menuOpen = false
    let start = Date()
    lazy var backupItem = menuItem(L("Back up now", "Jetzt sichern"), "arrow.clockwise", #selector(backupNow), self)

    func applicationDidFinishLaunching(_ n: Notification) {
        // a menu bar app has no visible menu bar, but ⌘C/⌘V/⌘X/⌘A/⌘Z in text fields only work through an Edit menu
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let editItem = NSMenuItem(); editItem.submenu = edit
        let main = NSMenu(); main.addItem(NSMenuItem()); main.addItem(editItem)
        NSApp.mainMenu = main

        let menu = NSMenu(); menu.delegate = self; menu.autoenablesItems = false
        let headerItem = NSMenuItem(); headerItem.view = header
        menu.addItem(headerItem)
        menu.addItem(.separator())
        menu.addItem(backupItem)
        menu.addItem(menuItem(L("Settings …", "Einstellungen …"), "gearshape", #selector(openSettings), self, key: ","))
        menu.addItem(menuItem(L("Open log", "Protokoll öffnen"), "doc.text.magnifyingglass", #selector(openLog), self))
        menu.addItem(menuItem(L("Snapdot on GitHub", "Snapdot auf GitHub"), "arrow.up.right.square", #selector(openProject), self))
        menu.addItem(.separator())
        menu.addItem(menuItem(L("Quit", "Beenden"), "power", #selector(quit), self, key: "q"))
        item.menu = menu
        // .common mode keeps the animation running while the menu is open
        let timer = Timer(timeInterval: 1.0 / 3, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer, forMode: .common)
        tick()
        if !config.isSetUp { settings.show() }
    }

    var lastICloud = 0.0, icloudBusy = false

    /// Keeps cloud-only files in the backed-up iCloud folders downloaded (every 15 min) when enabled.
    func keepICloudDownloaded(_ now: Double) {
        guard config.icloudDownload, !icloudBusy, now - lastICloud > 900 else { return }
        let paths = icloudPaths(config)
        guard !paths.isEmpty else { return }
        lastICloud = now; icloudBusy = true
        DispatchQueue.global(qos: .utility).async { requestICloudDownloads(paths); DispatchQueue.main.async { self.icloudBusy = false } }
    }

    func tick() {
        let now = Date().timeIntervalSince1970
        if now - lastRead > 2 {
            lastRead = now
            config = Config.load()
            let m = readModel(config, now: now)
            if m != model { model = m; header.model = m; drawnStatic = false }
            remindIfStale(now)
            keepICloudDownloaded(now)
        }
        guard model.mode != .idle || !drawnStatic else { return }
        let t = Date().timeIntervalSince(start)
        item.button?.image = barImage(model, t: t)
        if menuOpen { header.t = t }
        drawnStatic = true
    }

    // runs before the menu is laid out, so the header has its final size in time
    func menuNeedsUpdate(_ menu: NSMenu) {
        config = Config.load()
        model = readModel(config); header.model = model; header.t = Date().timeIntervalSince(start)
        backupItem.isEnabled = model.mode != .running && config.isSetUp
    }
    func menuWillOpen(_ menu: NSMenu) { menuOpen = true }
    func menuDidClose(_ menu: NSMenu) { menuOpen = false }

    @objc func backupNow() { triggerBackup() }
    @objc func openSettings() { settings.show() }
    @objc func openLog() { settings.show(page: .log) }
    @objc func openProject() { NSWorkspace.shared.open(projectURL) }
    @objc func quit() { NSApp.terminate(nil) }

    // at most one reminder a day once there was no successful backup for 3 days
    func remindIfStale(_ now: Double) {
        guard let last = mtime(stateDir + "/last-backup"), now - last >= 72 * 3600,
              now - (mtime(stateDir + "/reminded") ?? 0) > 86400 else { return }
        FileManager.default.createFile(atPath: stateDir + "/reminded", contents: nil)
        let days = Int((now - last) / 86400)
        let text = L("No backup for \(days) days.", "Seit \(days) Tagen kein Backup.")
        runDetached("/usr/bin/osascript", ["-e", "display notification \"\(text)\" with title \"Snapdot\" sound name \"Basso\""])
    }
}
