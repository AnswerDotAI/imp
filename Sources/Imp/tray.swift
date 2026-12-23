import AnswerUI
import AppKit
import Darwin
import Foundation
import ImpCore
import ServiceManagement
import UserNotifications
import WebKit

private var trayLockURL: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/com.answerdotai.imp/tray.lock") }

private func acquireTrayLock() -> Int32? {
    try? FileManager.default.createDirectory(at: trayLockURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let fd = open(trayLockURL.path, O_CREAT | O_RDWR, 0o600)
    guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else {
        if fd >= 0 { close(fd) }
        DistributedNotificationCenter.default().post(name: openManagerNotif, object: nil); return nil
    }
    return fd
}

@MainActor final class TrayHost: NSObject, NSApplicationDelegate, NSMenuDelegate, WKScriptMessageHandler, NSWindowDelegate, UNUserNotificationCenterDelegate {
    var statusItem: NSStatusItem?, config = loadConfig(), procs = [String: PluginProc](), menus = [String: MenuSpec]()
    var pendingImpUpdate: String?, catalogItems = [CatalogItem](), statusMsg = "", statusErr = false, busyRepo: String?, lockFD: Int32 = -1; var deviceFlow: DeviceFlowInfo?, deviceHandle: DeviceFlowHandle?
    var managerPanel: NSPanel?, managerWeb: WKWebView?, openManagerOnStart = false, finderLaunch = false, trayStarted = false, handledLaunch = false, lastNotifAt = Date.distantPast

    func applicationDidFinishLaunching(_ n: Notification) {
        UNUserNotificationCenter.current().delegate = self
        if !finderLaunch { setupTray(); return }
        if n.userInfo?[NSApplication.launchUserNotificationUserInfoKey] != nil {
            handledLaunch = true; DispatchQueue.main.asyncAfter(deadline: .now() + 2) { exit(0) }; return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self, !self.handledLaunch else { return }
            guard let fd = acquireTrayLock() else { exit(0) }
            self.lockFD = fd; self.setupTray()
        }
    }

    func setupTray() {
        trayStarted = true; installEditMenu()
        let si = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        si.isVisible = true
        if let img = NSImage(systemSymbolName: "bolt.shield.fill", accessibilityDescription: "Imp") { img.isTemplate = true; si.button?.image = img }
        else { si.button?.title = "Imp" }
        si.button?.toolTip = "Imp"
        let m = NSMenu(); m.delegate = self; si.menu = m; statusItem = si
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: configChangedNotif, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.config = loadConfig(); self?.reconcileProcs(); self?.refreshCatalog() } }
        dnc.addObserver(forName: openManagerNotif, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.openManager() } }
        reconcileProcs()
        if openManagerOnStart || config.installed.isEmpty { openManager() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.checkUpdates(manual: false) }
        Timer.scheduledTimer(withTimeInterval: 24 * 3600, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.checkUpdates(manual: false) } }
    }

    func application(_ app: NSApplication, open urls: [URL]) {
        let paths = urls.map(\.path); guard !paths.isEmpty else { return }
        if !trayStarted {
            handledLaunch = true; maybeUpdateAndReopen(paths)
            var rc: Int32 = 0; for p in paths { rc = openScript(p) }
            exit(rc)
        }
        let p = Process(); p.executableURL = URL(fileURLWithPath: exePath(getpid())); p.arguments = ["--open"] + paths; try? p.run()
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { if trayStarted && Date().timeIntervalSince(lastNotifAt) > 1.5 { openManager() }; return true }
    func applicationWillTerminate(_ n: Notification) { for pr in procs.values { pr.stop() }; procs.removeAll(); if lockFD >= 0 { close(lockFD) } }
    nonisolated func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification, withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) { done([.banner, .list]) }
    nonisolated func userNotificationCenter(_ c: UNUserNotificationCenter, didReceive r: UNNotificationResponse, withCompletionHandler done: @escaping () -> Void) {
        let id = r.actionIdentifier == UNNotificationDefaultActionIdentifier ? "a0" : r.actionIdentifier
        let cmd = (r.notification.request.content.userInfo["actions"] as? [String: String])?[id], finish = Box(done)
        let run: @MainActor @Sendable () -> Void = {
            self.handledLaunch = true; self.lastNotifAt = Date()
            if let cmd {
                let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/bash"); p.arguments = ["-lc", cmd]
                p.environment = scriptEnv(); p.standardInput = FileHandle.nullDevice; try? p.run()
            }
            finish.v()
            if !self.trayStarted { DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { exit(0) } }
        }
        if Thread.isMainThread { MainActor.assumeIsolated { run() } } else { DispatchQueue.main.async(execute: run) }
    }

    func reconcileProcs() {
        let wanted = Set(config.installed.values.filter { $0.manifest.kind == "plugin" && $0.enabled }.map(\.manifest.id))
        for (id, pr) in procs where !wanted.contains(id) || config.installed[id] != pr.plugin { pr.stop(); procs.removeValue(forKey: id); menus.removeValue(forKey: id) }
        for id in wanted where procs[id] == nil {
            guard let inst = config.installed[id] else { continue }
            let pr = PluginProc(inst) { [weak self] pid, spec in self?.menus[pid] = spec; self?.pushManagerState() }; procs[id] = pr; pr.start()
        }
    }

    private func mi(_ title: String, action: @escaping @MainActor () -> Void, enabled: Bool = true, checked: Bool = false) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: ""); item.isEnabled = enabled; item.state = checked ? .on : .off
        if enabled {
            let t = ClosureTarget(action); item.target = t; item.action = #selector(ClosureTarget.fire)
            objc_setAssociatedObject(item, &closureKey, t, .OBJC_ASSOCIATION_RETAIN)
        }
        return item
    }

    private func buildSubmenu(_ items: [MenuItemSpec], pluginId: String) -> NSMenu {
        let m = NSMenu(); m.autoenablesItems = false
        for s in items {
            if s.sep == true { m.addItem(.separator()); continue }
            if let kids = s.items {
                let it = NSMenuItem(title: s.title ?? "", action: nil, keyEquivalent: ""); it.submenu = buildSubmenu(kids, pluginId: pluginId); m.addItem(it)
            } else {
                let cid = s.id, en = (s.enabled ?? true) && cid != nil
                m.addItem(mi(s.title ?? "", action: { [weak self] in if let cid { self?.procs[pluginId]?.sendClick(cid) } }, enabled: en, checked: s.checked == true))
            }
        }
        return m
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems(); menu.autoenablesItems = false
        let plugins = config.installed.values.filter { $0.manifest.kind == "plugin" && $0.enabled }.sorted { $0.manifest.name < $1.manifest.name }
        for p in plugins {
            let spec = menus[p.manifest.id], it = NSMenuItem(title: spec?.title ?? p.manifest.name, action: nil, keyEquivalent: "")
            it.submenu = buildSubmenu(spec?.items ?? [MenuItemSpec(title: "Starting...", enabled: false)], pluginId: p.manifest.id); menu.addItem(it)
        }
        if !plugins.isEmpty { menu.addItem(.separator()) }
        if let v = pendingImpUpdate { menu.addItem(mi("Restart Imp to apply v\(v)") { [weak self] in self?.restartIntoNewImp() }) }
        menu.addItem(mi("Manage Plugins...") { [weak self] in self?.openManager() })
        menu.addItem(mi("Check for Updates") { [weak self] in self?.checkUpdates(manual: true) })
        menu.addItem(mi("Launch at Login", action: { [weak self] in self?.toggleLoginItem() }, checked: SMAppService.mainApp.status == .enabled))
        if let tok = loadGitHubTokens() {
            let gh = NSMenuItem(title: "GitHub: @\(tok.login ?? "signed in")", action: nil, keyEquivalent: "")
            let sub = NSMenu(); sub.addItem(mi("Sign out") { [weak self] in deleteGitHubTokens(); self?.pushManagerState() }); gh.submenu = sub; menu.addItem(gh)
        } else { menu.addItem(mi("Sign in to GitHub...") { [weak self] in self?.signInGitHub() }) }
        menu.addItem(.separator()); menu.addItem(mi("Quit Imp") { NSApplication.shared.terminate(nil) })
    }

    func toggleLoginItem() {
        do { if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() } else { try SMAppService.mainApp.register() } }
        catch { statusMsg = "Launch at Login: \(error.localizedDescription)"; statusErr = true }
        pushManagerState()
    }

    func signInGitHub() {
        deviceHandle?.cancel(); openManager()
        statusMsg = "Requesting GitHub sign-in code..."; statusErr = false; pushManagerState()
        deviceHandle = startGitHubDeviceFlow(
            onCode: { [weak self] info in self?.deviceFlow = info; self?.statusMsg = ""; self?.pushManagerState() },
            onDone: { [weak self] err in
                self?.deviceHandle = nil; self?.deviceFlow = nil
                self?.statusErr = err != nil; self?.statusMsg = err ?? "Signed in to GitHub."
                if err == nil { self?.refreshCatalog() }; self?.pushManagerState()
            })
    }

    func restartIntoNewImp() {
        for pr in procs.values { pr.stop() }; procs.removeAll(); if lockFD >= 0 { close(lockFD); lockFD = -1 }
        let app = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Imp.app").path
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/open"); p.arguments = ["-n", "-a", app, "--args", "--tray"]; try? p.run()
        NSApplication.shared.terminate(nil)
    }

    func checkUpdates(manual: Bool) {
        let curCfg = config
        DispatchQueue.global().async { [weak self] in
            if let v = checkAndInstallImpUpdate() {
                DispatchQueue.main.async { [weak self] in self?.pendingImpUpdate = v; if notifyAuthorized() { _ = notify("Imp updated to \(v)", "Choose Restart Imp from the menu bar to apply.") } }
            }
            var updated = [String](), stoppedAny = false
            for (id, inst) in curCfg.installed where inst.manifest.kind == "plugin" {
                guard let rel = ghLatestRelease(repo: inst.repo) else { continue }
                let ver = rel.tag_name.hasPrefix("v") ? String(rel.tag_name.dropFirst()) : rel.tag_name
                guard isNewer(ver, than: inst.version) else { continue }
                let pr = Box<PluginProc?>(nil)
                DispatchQueue.main.sync { [weak self] in MainActor.assumeIsolated { pr.v = self?.procs.removeValue(forKey: id) } }
                if let p = pr.v { p.stop(); stoppedAny = true }
                var cfg = loadConfig(); if installPluginRepo(inst.repo, config: &cfg) == nil { updated.append("\(inst.manifest.name) \(ver)") }
            }
            DispatchQueue.main.async { [weak self] in
                if stoppedAny || !updated.isEmpty { self?.config = loadConfig(); self?.reconcileProcs(); self?.pushManagerState() }
                if !updated.isEmpty, notifyAuthorized() { _ = notify("Imp plugins updated", updated.joined(separator: ", ")) }
                else if updated.isEmpty && manual { self?.statusMsg = "Everything is up to date."; self?.pushManagerState() }
            }
        }
    }

    private func managerState() -> ManagerState {
        ManagerState(version: impVersion, status: statusMsg, statusErr: statusErr, loginItem: SMAppService.mainApp.status == .enabled,
            busyRepo: busyRepo, login: loadGitHubTokens()?.login, pendingUpdate: pendingImpUpdate, deviceFlow: deviceFlow,
            catalogs: config.catalogs, installed: config.installed, items: catalogItems, states: pluginStates())
    }

    func openManager() {
        if let p = managerPanel { NSApplication.shared.activate(ignoringOtherApps: true); p.makeKeyAndOrderFront(nil); refreshCatalog(); return }
        let cfg = WKWebViewConfiguration(); cfg.userContentController.add(self, name: "imp")
        let wv = WKWebView(frame: .zero, configuration: cfg), p = makePanel("Imp", wv, w: 500, h: 480, frame: nil)
        p.level = .normal; p.styleMask.insert(.resizable); p.delegate = self; managerPanel = p; managerWeb = wv
        wv.loadHTMLString(renderManagerPage(managerState()), baseURL: nil)
        NSApplication.shared.activate(ignoringOtherApps: true); p.makeKeyAndOrderFront(nil); refreshCatalog()
    }
    func windowWillClose(_ n: Notification) { deviceHandle?.cancel(); deviceHandle = nil; deviceFlow = nil; managerPanel = nil; managerWeb = nil }

    func refreshCatalog() {
        let cfg = config
        DispatchQueue.global().async { [weak self] in let items = fetchCatalogItems(cfg); DispatchQueue.main.async { self?.catalogItems = items; self?.pushManagerState() } }
    }

    private func pluginStates() -> [String: String] {
        var out = [String: String]()
        for (id, inst) in config.installed where inst.manifest.kind == "plugin" {
            if !inst.enabled { out[id] = "paused" }
            else if menus[id]?.items.first?.title == "Restarting..." { out[id] = "restarting" }
            else if procs[id] != nil { out[id] = "running" }
            else { out[id] = "stopped" }
        }
        return out
    }

    func pushManagerState() {
        guard let wv = managerWeb else { return }
        wv.evaluateJavaScript(morphCall(renderManagerBody(managerState())), completionHandler: nil)
    }

    func userContentController(_ ucc: WKUserContentController, didReceive m: WKScriptMessage) {
        guard let d = m.body as? [String: Any], let cmd = d["cmd"] as? String else { return }
        switch cmd {
        case "ready": pushManagerState()
        case "clearStatus": statusMsg = ""; statusErr = false; pushManagerState()
        case "refresh": statusMsg = "Refreshing..."; statusErr = false; pushManagerState(); refreshCatalog()
        case "signin": signInGitHub()
        case "cancelSignIn": deviceHandle?.cancel(); deviceHandle = nil; deviceFlow = nil; statusMsg = ""; statusErr = false; pushManagerState()
        case "signout": deleteGitHubTokens(); statusMsg = "Signed out."; statusErr = false; pushManagerState()
        case "toggleLogin": toggleLoginItem()
        case "restartImp": restartIntoNewImp()
        case "copyText": if let t = d["text"] as? String { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(t, forType: .string) }
        case "openURL": if let s = d["url"] as? String, let u = URL(string: s) { NSWorkspace.shared.open(u) }
        case "openLog":
            guard let id = d["id"] as? String else { return }
            let u = logsDir.appendingPathComponent("\(id).log")
            if FileManager.default.fileExists(atPath: u.path) { NSWorkspace.shared.open(u) }
            else { statusMsg = "No log file yet for \(id)."; statusErr = false; pushManagerState() }
        case "addCatalog":
            guard let raw = d["repo"] as? String, let repo = normalizeRepo(raw) else { statusMsg = "Enter owner/repo."; statusErr = true; pushManagerState(); return }
            if !config.catalogs.contains(repo) { config.catalogs.append(repo); saveConfig(config) }
            statusMsg = "Added catalog \(repo)."; statusErr = false; pushManagerState(); refreshCatalog()
        case "removeCatalog":
            if let repo = d["repo"] as? String { config.catalogs.removeAll { $0 == repo }; saveConfig(config); statusErr = false; refreshCatalog() }
        case "install":
            guard let repo = d["repo"] as? String, busyRepo == nil else { return }
            let old = config.installed.values.first(where: { $0.repo == repo }).flatMap { procs.removeValue(forKey: $0.manifest.id) }
            busyRepo = repo; statusMsg = "Installing \(repo)..."; statusErr = false; pushManagerState()
            DispatchQueue.global().async { [weak self] in
                old?.stop(); var cfg = loadConfig(); let err = installPluginRepo(repo, config: &cfg)
                DispatchQueue.main.async { self?.busyRepo = nil; self?.config = loadConfig(); self?.reconcileProcs(); self?.statusErr = err != nil; self?.statusMsg = err ?? "Installed \(repo)."; self?.pushManagerState() }
            }
        case "uninstall":
            guard let id = d["id"] as? String else { return }
            procs[id]?.stop(); procs.removeValue(forKey: id); menus.removeValue(forKey: id)
            var cfg = loadConfig(); let err = uninstallPlugin(id, config: &cfg)
            config = loadConfig(); statusErr = err != nil; statusMsg = err ?? "Uninstalled \(id)."; pushManagerState()
        case "toggle":
            guard let id = d["id"] as? String, var inst = config.installed[id] else { return }
            inst.enabled.toggle(); config.installed[id] = inst; saveConfig(config); reconcileProcs(); pushManagerState()
        case "update": statusMsg = "Checking for updates..."; statusErr = false; pushManagerState(); checkUpdates(manual: true)
        default: break
        }
    }
}

@MainActor func runTray(openManager: Bool = false, finderLaunch: Bool = false) -> Int32 {
    var fd: Int32 = -1
    if !finderLaunch { guard let f = acquireTrayLock() else { return 0 }; fd = f }
    let app = NSApplication.shared; app.setActivationPolicy(.accessory)
    let host = TrayHost(); host.lockFD = fd; host.openManagerOnStart = openManager; host.finderLaunch = finderLaunch; app.delegate = host
    withExtendedLifetime(host) { app.run() }
    return 0
}
