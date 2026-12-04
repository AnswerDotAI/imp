import CryptoKit
import Darwin
import Foundation
import ImpCore

let configChangedNotif = Notification.Name("com.answerdotai.imp.configChanged")
let openManagerNotif = Notification.Name("com.answerdotai.imp.openManager")

private var homeDir: URL { FileManager.default.homeDirectoryForCurrentUser }
private var configURL: URL { homeDir.appendingPathComponent(".config/imp/config.json") }
var pluginsDir: URL { homeDir.appendingPathComponent("Library/Application Support/Imp/plugins") }
var logsDir: URL { homeDir.appendingPathComponent("Library/Logs/Imp") }

func loadConfig() -> ImpConfig { (try? Data(contentsOf: configURL)).flatMap { try? JSONDecoder().decode(ImpConfig.self, from: $0) } ?? ImpConfig() }
func saveConfig(_ cfg: ImpConfig) {
    try? FileManager.default.createDirectory(at: configURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    if let data = try? enc.encode(cfg) { try? data.write(to: configURL, options: .atomic) }
}
func notifyConfigChanged() { DistributedNotificationCenter.default().post(name: configChangedNotif, object: nil) }

func addCatalog(_ raw: String) -> Int32 {
    guard let repo = normalizeRepo(raw) else { FileHandle.standardError.write("Imp: expected owner/repo, got \(raw)\n".data(using: .utf8)!); return usageExit }
    var cfg = loadConfig()
    if !cfg.catalogs.contains(repo) { cfg.catalogs.append(repo); saveConfig(cfg); notifyConfigChanged() }
    print("catalog added: \(repo)"); return 0
}

func removeCatalog(_ raw: String) -> Int32 {
    let target = normalizeRepo(raw) ?? raw; var cfg = loadConfig()
    cfg.catalogs.removeAll { $0 == target }; saveConfig(cfg); notifyConfigChanged()
    print("catalog removed: \(target)"); return 0
}

func installPluginCLI(_ raw: String) -> Int32 {
    guard let repo = normalizeRepo(raw) else { FileHandle.standardError.write("Imp: expected owner/repo, got \(raw)\n".data(using: .utf8)!); return usageExit }
    var cfg = loadConfig()
    if let err = installPluginRepo(repo, config: &cfg) { FileHandle.standardError.write("Imp: \(err)\n".data(using: .utf8)!); return 1 }
    notifyConfigChanged(); print("installed: \(repo)"); return 0
}

struct CatalogItem: Codable, Sendable { var repo, catalog, name, description: String; var manifest: PluginManifest?; var error: String? }

func fetchCatalogItems(_ cfg: ImpConfig) -> [CatalogItem] {
    var out = [CatalogItem](), seen = Set<String>()
    for catRepo in cfg.catalogs {
        guard let d = ghRawFile(repo: catRepo, path: "catalog.json"), let cat = try? JSONDecoder().decode(CatalogSpec.self, from: d) else {
            out.append(CatalogItem(repo: catRepo, catalog: catRepo, name: catRepo, description: "", manifest: nil, error: "Cannot fetch catalog.json (sign in to GitHub if private)."))
            continue
        }
        let cn = cat.name ?? catRepo
        for e in cat.repos {
            guard let repo = normalizeRepo(e.repo), seen.insert(repo).inserted else { continue }
            if let md = ghRawFile(repo: repo, path: "imp.json"), let m = try? JSONDecoder().decode(PluginManifest.self, from: md) {
                out.append(CatalogItem(repo: repo, catalog: cn, name: m.name, description: m.description ?? e.description ?? "", manifest: m, error: nil))
            } else { out.append(CatalogItem(repo: repo, catalog: cn, name: e.name ?? repo, description: e.description ?? "", manifest: nil, error: "Cannot fetch imp.json.")) }
        }
    }
    return out
}

private func runScript(_ data: Data) -> String? {
    let f = FileManager.default.temporaryDirectory.appendingPathComponent("imp-\(UUID().uuidString).sh")
    defer { try? FileManager.default.removeItem(at: f) }
    do { try data.write(to: f) } catch { return error.localizedDescription }
    var env = scriptEnv(); env["IMP_BIN"] = exePath(getpid()); if let r = Bundle.main.resourceURL?.path { env["IMP_RESOURCES"] = r }
    let (rc, out) = runCmd("/bin/bash", [f.path], env: env)
    return rc == 0 ? nil : (out.isEmpty ? "script exited \(rc)" : out)
}

private func findBinary(_ bin: String, in dir: URL) -> URL? {
    let fm = FileManager.default, direct = dir.appendingPathComponent(bin)
    if fm.fileExists(atPath: direct.path) { return direct }
    return (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil))?.map { $0.appendingPathComponent(bin) }.first { fm.fileExists(atPath: $0.path) }
}

func installPluginRepo(_ repo: String, config: inout ImpConfig) -> String? {
    guard let md = ghRawFile(repo: repo, path: "imp.json"), let m = try? JSONDecoder().decode(PluginManifest.self, from: md) else { return "Cannot fetch imp.json from \(repo)" }
    if m.kind == "installer" {
        guard let path = m.install, let sd = ghRawFile(repo: repo, path: path) else { return "Cannot fetch installer script \(m.install ?? "")" }
        if let err = runScript(sd) { return err }
        let ver = ghLatestRelease(repo: repo).map { $0.tag_name.hasPrefix("v") ? String($0.tag_name.dropFirst()) : $0.tag_name } ?? "main"
        config.installed[m.id] = InstalledPlugin(repo: repo, version: ver, enabled: true, manifest: m, installedAt: Int(Date().timeIntervalSince1970 * 1000)); saveConfig(config); return nil
    }
    guard let rel = ghLatestRelease(repo: repo) else { return "No GitHub Release found for \(repo)" }
    guard let assetTpl = m.asset, let binName = m.bin else { return "imp.json missing asset or bin" }
    let assetName = expandAsset(assetTpl, tag: rel.tag_name)
    guard let asset = rel.assets.first(where: { $0.name == assetName }) else { return "Release \(rel.tag_name) missing asset \(assetName)" }
    let fm = FileManager.default, tmp = pluginsDir.appendingPathComponent(".tmp-\(UUID().uuidString)")
    try? fm.createDirectory(at: tmp, withIntermediateDirectories: true); defer { try? fm.removeItem(at: tmp) }
    let dl = tmp.appendingPathComponent(assetName)
    if let err = ghDownloadAsset(asset, to: dl) { return err }
    if let sumName = m.sha256, let sa = rel.assets.first(where: { $0.name == sumName }) {
        let sf = tmp.appendingPathComponent(sumName)
        if let err = ghDownloadAsset(sa, to: sf) { return err }
        guard let sumText = try? String(contentsOf: sf, encoding: .utf8), let want = parseSha256Sums(sumText, asset: assetName),
              let dlData = try? Data(contentsOf: dl),
              SHA256.hash(data: dlData).map({ String(format: "%02x", $0) }).joined() == want else { return "SHA-256 verification failed for \(assetName)" }
    }
    let extDir = tmp.appendingPathComponent("ext"); try? fm.createDirectory(at: extDir, withIntermediateDirectories: true)
    if assetName.hasSuffix(".tar.gz") || assetName.hasSuffix(".tgz") {
        let (rc, out) = runCmd("/usr/bin/tar", ["-xzf", dl.path, "-C", extDir.path]); if rc != 0 { return "tar failed: \(out)" }
    } else if assetName.hasSuffix(".zip") {
        let (rc, out) = runCmd("/usr/bin/ditto", ["-x", "-k", dl.path, extDir.path]); if rc != 0 { return "ditto failed: \(out)" }
    } else { try? fm.copyItem(at: dl, to: extDir.appendingPathComponent(binName)) }
    guard let foundBin = findBinary(binName, in: extDir) else { return "Binary \(binName) missing from \(assetName)" }
    try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: foundBin.path)
    let destDir = pluginsDir.appendingPathComponent(m.id), srcDir = foundBin.deletingLastPathComponent()
    do {
        if fm.fileExists(atPath: destDir.path) { _ = try fm.replaceItemAt(destDir, withItemAt: srcDir) } else { try fm.moveItem(at: srcDir, to: destDir) }
    } catch { return "Install swap failed: \(error.localizedDescription)" }
    let ver = rel.tag_name.hasPrefix("v") ? String(rel.tag_name.dropFirst()) : rel.tag_name
    config.installed[m.id] = InstalledPlugin(repo: repo, version: ver, enabled: config.installed[m.id]?.enabled ?? true, manifest: m, installedAt: Int(Date().timeIntervalSince1970 * 1000))
    saveConfig(config)
    let missing = (m.permissions ?? []).filter { !checkName($0) }
    if !missing.isEmpty {
        let p = Process(); p.executableURL = URL(fileURLWithPath: exePath(getpid())); p.arguments = ["--grant", missing.joined(separator: ",")]; try? p.run()
    }
    return nil
}

func uninstallPlugin(_ id: String, config: inout ImpConfig) -> String? {
    if let inst = config.installed[id], inst.manifest.kind == "installer", let un = inst.manifest.uninstall,
       let sd = ghRawFile(repo: inst.repo, path: un), let err = runScript(sd) { return err }
    try? FileManager.default.removeItem(at: pluginsDir.appendingPathComponent(id))
    config.installed.removeValue(forKey: id); saveConfig(config); return nil
}

final class PluginProc: @unchecked Sendable {
    let plugin: InstalledPlugin, onMenu: @MainActor (String, MenuSpec) -> Void
    private let lock = NSLock()
    private var proc: Process?, stdinFH: FileHandle?, stopping = false, attempt = 0, startedAt = Date()

    init(_ plugin: InstalledPlugin, onMenu: @escaping @MainActor (String, MenuSpec) -> Void) { self.plugin = plugin; self.onMenu = onMenu }

    func start() {
        lock.lock(); defer { lock.unlock() }
        guard !stopping, let bin = plugin.manifest.bin else { return }
        let exe = pluginsDir.appendingPathComponent(plugin.manifest.id).appendingPathComponent(bin)
        guard FileManager.default.fileExists(atPath: exe.path) else { return }
        let p = Process(), inPipe = Pipe(), outPipe = Pipe()
        var env = scriptEnv(); env["IMP_BIN"] = exePath(getpid()); env["IMP_PLUGIN_ID"] = plugin.manifest.id; env["IMP_PLUGIN_VERSION"] = plugin.version; if let r = Bundle.main.resourceURL?.path { env["IMP_RESOURCES"] = r }
        p.executableURL = exe; p.arguments = plugin.manifest.args ?? []; p.environment = env; p.standardInput = inPipe; p.standardOutput = outPipe
        try? FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        let logURL = logsDir.appendingPathComponent("\(plugin.manifest.id).log")
        if !FileManager.default.fileExists(atPath: logURL.path) { FileManager.default.createFile(atPath: logURL.path, contents: nil) }
        if let lh = try? FileHandle(forWritingTo: logURL) { lh.seekToEndOfFile(); p.standardError = lh }
        do { try p.run() } catch { return }
        proc = p; stdinFH = inPipe.fileHandleForWriting; startedAt = Date()
        outPipe.fileHandleForWriting.closeFile(); inPipe.fileHandleForReading.closeFile()
        let outFH = outPipe.fileHandleForReading, id = plugin.manifest.id, name = plugin.manifest.name, onMenu = self.onMenu
        DispatchQueue.global().async { [weak self] in
            var buf = Data()
            while case let chunk = outFH.availableData, !chunk.isEmpty {
                buf.append(chunk)
                while let nl = buf.firstIndex(of: 0x0a) {
                    let line = Data(buf[..<nl]); buf.removeSubrange(...nl)
                    if let spec = try? JSONDecoder().decode(MenuSpec.self, from: line) { DispatchQueue.main.async { onMenu(id, spec) } }
                }
            }
            p.waitUntilExit()
            guard let self else { return }
            self.lock.lock()
            let wasStopping = self.stopping; if Date().timeIntervalSince(self.startedAt) > 30 { self.attempt = 0 }
            self.attempt += 1; let delay = Double(min(30, 1 << min(self.attempt, 5))); self.proc = nil; self.stdinFH = nil
            self.lock.unlock()
            guard !wasStopping else { return }
            DispatchQueue.main.async { self.onMenu(id, MenuSpec(title: name, items: [MenuItemSpec(title: "Restarting...", enabled: false)])) }
            DispatchQueue.global().asyncAfter(deadline: .now() + delay) { self.start() }
        }
    }

    func sendClick(_ clickId: String) {
        lock.lock(); let fh = stdinFH; lock.unlock()
        if let fh, let data = try? JSONSerialization.data(withJSONObject: ["click": clickId]) { try? fh.write(contentsOf: data + Data("\n".utf8)) }
    }

    func stop() {
        lock.lock(); stopping = true; let p = proc; let fh = stdinFH; proc = nil; stdinFH = nil; lock.unlock()
        try? fh?.close(); guard let p, p.isRunning else { return }
        p.terminate()
        let deadline = Date().addingTimeInterval(2); while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if p.isRunning { kill(p.processIdentifier, SIGKILL) }
    }
}
