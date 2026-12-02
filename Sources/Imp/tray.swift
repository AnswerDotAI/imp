import AppKit
import Darwin
import Foundation
import ImpCore
import ServiceManagement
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

@MainActor final class TrayHost: NSObject, NSApplicationDelegate, NSMenuDelegate, WKScriptMessageHandler, NSWindowDelegate {
    var statusItem: NSStatusItem!, config = loadConfig(), procs = [String: PluginProc](), menus = [String: MenuSpec]()
    var pendingImpUpdate: String?, catalogItems = [CatalogItem](), statusMsg = "", lockFD: Int32 = -1
    var managerPanel: NSPanel?, managerWeb: WKWebView?, openManagerOnStart = false

    func applicationDidFinishLaunching(_ n: Notification) {
        installEditMenu()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let img = NSImage(systemSymbolName: "bolt.shield.fill", accessibilityDescription: "Imp") { img.isTemplate = true; statusItem.button?.image = img }
        else { statusItem.button?.title = "Imp" }
        let m = NSMenu(); m.delegate = self; statusItem.menu = m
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
        let p = Process(); p.executableURL = URL(fileURLWithPath: exePath(getpid())); p.arguments = ["--open"] + paths; try? p.run()
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { openManager(); return true }
    func applicationWillTerminate(_ n: Notification) { for pr in procs.values { pr.stop() }; procs.removeAll(); if lockFD >= 0 { close(lockFD) } }

    func reconcileProcs() {
        let wanted = Set(config.installed.values.filter { $0.manifest.kind == "plugin" && $0.enabled }.map(\.manifest.id))
        for (id, pr) in procs where !wanted.contains(id) { pr.stop(); procs.removeValue(forKey: id); menus.removeValue(forKey: id) }
        for id in wanted where procs[id] == nil {
            guard let inst = config.installed[id] else { continue }
            let pr = PluginProc(inst) { [weak self] pid, spec in self?.menus[pid] = spec }; procs[id] = pr; pr.start()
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
        catch { _ = alert("Launch at Login", error.localizedDescription, buttons: ["OK"]) }
    }

    func signInGitHub() {
        startGitHubDeviceFlow { [weak self] err in
            self?.statusMsg = err ?? "Signed in to GitHub."; if err == nil { self?.refreshCatalog() }; self?.pushManagerState()
        }
    }

    func restartIntoNewImp() {
        for pr in procs.values { pr.stop() }; procs.removeAll(); if lockFD >= 0 { close(lockFD); lockFD = -1 }
        let exe = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Imp.app/Contents/MacOS/Imp").path
        var env = ProcessInfo.processInfo.environment; env["IMP_NO_UPDATE"] = "1"
        execve(exe, [exe, "--tray"].map { strdup($0) } + [nil], env.map { strdup("\($0.key)=\($0.value)") } + [nil]); _exit(127)
    }

    func checkUpdates(manual: Bool) {
        let curCfg = config
        DispatchQueue.global().async { [weak self] in
            if let v = checkAndInstallImpUpdate() {
                DispatchQueue.main.async { self?.pendingImpUpdate = v; if notifyAuthorized() { _ = notify("Imp updated to \(v)", "Choose Restart Imp from the menu bar to apply.") } }
            }
            var updated = [String](), stoppedAny = false
            for (id, inst) in curCfg.installed where inst.manifest.kind == "plugin" {
                guard let rel = ghLatestRelease(repo: inst.repo) else { continue }
                let ver = rel.tag_name.hasPrefix("v") ? String(rel.tag_name.dropFirst()) : rel.tag_name
                guard isNewer(ver, than: inst.version) else { continue }
                let pr = Box<PluginProc?>(nil)
                DispatchQueue.main.sync { MainActor.assumeIsolated { pr.v = self?.procs.removeValue(forKey: id) } }
                if let p = pr.v { p.stop(); stoppedAny = true }
                var cfg = loadConfig(); if installPluginRepo(inst.repo, config: &cfg) == nil { updated.append("\(inst.manifest.name) \(ver)") }
            }
            DispatchQueue.main.async {
                if stoppedAny || !updated.isEmpty { self?.config = loadConfig(); self?.reconcileProcs(); self?.pushManagerState() }
                if !updated.isEmpty, notifyAuthorized() { _ = notify("Imp plugins updated", updated.joined(separator: ", ")) }
                else if updated.isEmpty && manual { self?.statusMsg = "Everything is up to date."; self?.pushManagerState() }
            }
        }
    }

    func openManager() {
        if let p = managerPanel { NSApplication.shared.activate(ignoringOtherApps: true); p.makeKeyAndOrderFront(nil); refreshCatalog(); return }
        let cfg = WKWebViewConfiguration(); cfg.userContentController.add(self, name: "imp")
        let wv = WKWebView(frame: .zero, configuration: cfg), p = makePanel("Imp — Manage Plugins", wv, w: 620, h: 480, frame: nil)
        p.styleMask.insert(.resizable); p.delegate = self; managerPanel = p; managerWeb = wv
        wv.loadHTMLString(managerHTML, baseURL: nil); NSApplication.shared.activate(ignoringOtherApps: true); p.makeKeyAndOrderFront(nil); refreshCatalog()
    }
    func windowWillClose(_ n: Notification) { managerPanel = nil; managerWeb = nil }

    func refreshCatalog() {
        let cfg = config
        DispatchQueue.global().async { [weak self] in let items = fetchCatalogItems(cfg); DispatchQueue.main.async { self?.catalogItems = items; self?.pushManagerState() } }
    }

    func pushManagerState() {
        guard let wv = managerWeb else { return }
        struct Payload: Encodable { let version, status: String; let login: String?; let catalogs: [String]; let installed: [String: InstalledPlugin]; let items: [CatalogItem] }
        let p = Payload(version: impVersion, status: statusMsg, login: loadGitHubTokens()?.login, catalogs: config.catalogs, installed: config.installed, items: catalogItems)
        if let data = try? JSONEncoder().encode(p), let js = String(data: data, encoding: .utf8) { wv.evaluateJavaScript("window.render&&window.render(\(js))", completionHandler: nil) }
    }

    func userContentController(_ ucc: WKUserContentController, didReceive m: WKScriptMessage) {
        guard let d = m.body as? [String: Any], let cmd = d["cmd"] as? String else { return }
        switch cmd {
        case "ready": pushManagerState()
        case "refresh": statusMsg = "Refreshing..."; pushManagerState(); refreshCatalog()
        case "signin": signInGitHub()
        case "signout": deleteGitHubTokens(); statusMsg = "Signed out."; pushManagerState()
        case "addCatalog":
            guard let raw = d["repo"] as? String, let repo = normalizeRepo(raw) else { statusMsg = "Enter owner/repo."; pushManagerState(); return }
            if !config.catalogs.contains(repo) { config.catalogs.append(repo); saveConfig(config) }
            statusMsg = "Added catalog \(repo)."; pushManagerState(); refreshCatalog()
        case "removeCatalog":
            if let repo = d["repo"] as? String { config.catalogs.removeAll { $0 == repo }; saveConfig(config); refreshCatalog() }
        case "install":
            guard let repo = d["repo"] as? String else { return }
            let old = config.installed.values.first(where: { $0.repo == repo }).flatMap { procs.removeValue(forKey: $0.manifest.id) }
            statusMsg = "Installing \(repo)..."; pushManagerState()
            DispatchQueue.global().async { [weak self] in
                old?.stop(); var cfg = loadConfig(); let err = installPluginRepo(repo, config: &cfg)
                DispatchQueue.main.async { self?.config = loadConfig(); self?.reconcileProcs(); self?.statusMsg = err ?? "Installed \(repo)."; self?.pushManagerState() }
            }
        case "uninstall":
            guard let id = d["id"] as? String else { return }
            procs[id]?.stop(); procs.removeValue(forKey: id); menus.removeValue(forKey: id)
            var cfg = loadConfig(); let err = uninstallPlugin(id, config: &cfg)
            config = loadConfig(); statusMsg = err ?? "Uninstalled \(id)."; pushManagerState()
        case "toggle":
            guard let id = d["id"] as? String, var inst = config.installed[id] else { return }
            inst.enabled.toggle(); config.installed[id] = inst; saveConfig(config); reconcileProcs(); pushManagerState()
        case "update": statusMsg = "Checking for updates..."; pushManagerState(); checkUpdates(manual: true)
        default: break
        }
    }
}

@MainActor func runTray(openManager: Bool = false) -> Int32 {
    guard let fd = acquireTrayLock() else { return 0 }
    let app = NSApplication.shared; app.setActivationPolicy(.accessory)
    let host = TrayHost(); host.lockFD = fd; host.openManagerOnStart = openManager; app.delegate = host
    withExtendedLifetime(host) { app.run() }
    return 0
}

private let managerHTML = """
<!doctype html><html><head><meta charset=utf-8><style>
:root{color-scheme:light dark;font:13px -apple-system,sans-serif}body{margin:16px;background:Canvas;color:CanvasText}
.r,.b{display:flex;gap:8px;align-items:center;justify-content:space-between}.b{margin-bottom:12px;flex-wrap:wrap}
.c{border:1px solid color-mix(in srgb,CanvasText 18%,transparent);border-radius:8px;padding:10px 12px;margin:8px 0}
.m{opacity:.65;font-size:12px}input{flex:1;padding:5px 8px;border-radius:6px;border:1px solid color-mix(in srgb,CanvasText 25%,transparent);background:Field;color:FieldText}
button{padding:4px 10px;border-radius:6px;cursor:pointer}h3{margin:14px 0 6px;font-size:12px;text-transform:uppercase;opacity:.7}
</style></head><body><div id=app>Loading...</div><script>
const post=m=>webkit.messageHandlers.imp.postMessage(m),esc=s=>String(s||'').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
window.render=s=>{
  const byRepo={},seen=new Set(),all=[]; for(const p of Object.values(s.installed||{})) byRepo[p.repo]=p;
  for(const it of s.items||[]){ seen.add(it.repo); all.push(it); }
  for(const p of Object.values(s.installed||{})) if(!seen.has(p.repo)) all.push({repo:p.repo,name:p.manifest.name,description:p.manifest.description||'',manifest:p.manifest});
  let h=`<div class=b><b>Imp v${esc(s.version)}</b><div class=r>${s.login?`<span class=m>@${esc(s.login)}</span><button onclick="post({cmd:'signout'})">Sign out</button>`:`<button onclick="post({cmd:'signin'})">Sign in to GitHub</button>`}<button onclick="post({cmd:'update'})">Check Updates</button><button onclick="post({cmd:'refresh'})">Refresh</button></div></div>`;
  if(s.status) h+=`<div class=m style="margin-bottom:8px">${esc(s.status)}</div>`;
  h+=`<h3>Catalogs</h3><div class=b><input id=cat placeholder="owner/repo (e.g. AnswerDotAI/imp-catalog)"><button onclick="post({cmd:'addCatalog',repo:document.getElementById('cat').value})">Add</button></div>`;
  for(const c of s.catalogs||[]) h+=`<div class="c r"><span>${esc(c)}</span><button onclick="post({cmd:'removeCatalog',repo:'${esc(c)}'})">Remove</button></div>`;
  h+=`<h3>Plugins & Tools</h3>`+(all.length?'':`<div class=m>No catalog items yet. Add a catalog repo above or run an .impsh setup script.</div>`);
  for(const it of all){ const inst=byRepo[it.repo],m=it.manifest;
    const btns=inst?(m&&m.kind==='plugin'?`<button onclick="post({cmd:'toggle',id:'${esc(inst.manifest.id)}'})">${inst.enabled?'Disable':'Enable'}</button>`:'')+`<button onclick="post({cmd:'install',repo:'${esc(it.repo)}'})">Reinstall</button><button onclick="post({cmd:'uninstall',id:'${esc(inst.manifest.id)}'})">Uninstall</button>`:(m?`<button onclick="post({cmd:'install',repo:'${esc(it.repo)}'})">Install</button>`:'');
    h+=`<div class=c><div class=r><div><b>${esc(it.name)}</b> <span class=m>${esc(it.repo)}${inst?' · v'+esc(inst.version):''}</span><div class=m>${esc(it.error||it.description)}</div></div><div class=r>${btns}</div></div></div>`;
  }
  document.getElementById('app').innerHTML=h;
}; post({cmd:'ready'});
</script></body></html>
"""
