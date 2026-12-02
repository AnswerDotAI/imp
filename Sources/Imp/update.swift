import Darwin
import Foundation
import ImpCore

private let impRepo = "https://github.com/AnswerDotAI/imp", impBundleID = "com.answerdotai.imp", impTeamID = "9T4M7L8547"
private let lsregisterPath = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
private let updateInterval: TimeInterval = 24 * 3600
private var homeURL: URL { FileManager.default.homeDirectoryForCurrentUser }
private var impAppURL: URL { homeURL.appendingPathComponent("Applications/Imp.app") }
private var updateCacheURL: URL { homeURL.appendingPathComponent("Library/Caches/com.answerdotai.imp/last-update-check") }

private func isDevSymlink() -> Bool { ((try? FileManager.default.attributesOfItem(atPath: impAppURL.path)[.type]) as? FileAttributeType) == .typeSymbolicLink }
private func canAutoUpdate() -> Bool { ProcessInfo.processInfo.environment["IMP_NO_UPDATE"] != "1" && !isDevSymlink() && exePath(getpid()).hasPrefix(impAppURL.path + "/") }
private func isCheckDue() -> Bool { ((try? FileManager.default.attributesOfItem(atPath: updateCacheURL.path)[.modificationDate]) as? Date).map { Date().timeIntervalSince($0) >= updateInterval } ?? true }
private func touchCheckCache() { try? FileManager.default.createDirectory(at: updateCacheURL.deletingLastPathComponent(), withIntermediateDirectories: true); try? Data().write(to: updateCacheURL) }

func runCmd(_ exe: String, _ args: [String], env: [String: String]? = nil) -> (Int32, String) {
    let p = Process(), pipe = Pipe()
    p.executableURL = URL(fileURLWithPath: exe); p.arguments = args; if let env { p.environment = env }; p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (127, error.localizedDescription) }
    pipe.fileHandleForWriting.closeFile()
    let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    p.waitUntilExit()
    return (p.terminationStatus, out)
}

private func latestReleaseVersion(timeout: Int) -> String? {
    let (rc, out) = runCmd("/usr/bin/curl", ["-fsSI", "-o", "/dev/null", "-w", "%{redirect_url}", "--max-time", "\(timeout)", "\(impRepo)/releases/latest"])
    return rc == 0 ? URL(string: out.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap(parseReleaseTag) : nil
}

private struct UpdateError: Error { let msg: String }

private func installRelease() -> String? {
    let fm = FileManager.default, tmp = impAppURL.deletingLastPathComponent().appendingPathComponent(".Imp-update-\(getpid())")
    try? fm.createDirectory(at: tmp, withIntermediateDirectories: true); defer { try? fm.removeItem(at: tmp) }
    let zip = tmp.appendingPathComponent("Imp.app.zip"), newApp = tmp.appendingPathComponent("Imp.app")
    func step(_ exe: String, _ args: [String], _ label: String) throws -> String {
        let (rc, out) = runCmd(exe, args); guard rc == 0 else { throw UpdateError(msg: "\(label): \(out)") }; return out
    }
    do {
        _ = try step("/usr/bin/curl", ["-fsSL", "--max-time", "60", "\(impRepo)/releases/latest/download/Imp.app.zip", "-o", zip.path], "download failed")
        _ = try step("/usr/bin/ditto", ["-x", "-k", zip.path, tmp.path], "extract failed")
        guard fm.fileExists(atPath: newApp.path) else { throw UpdateError(msg: "Imp.app missing from archive") }
        _ = try step("/usr/bin/codesign", ["--verify", "--strict", "--deep", newApp.path], "signature invalid")
        let req = try step("/usr/bin/codesign", ["-dr", "-", newApp.path], "signing requirement check failed")
        guard req.contains("identifier \"\(impBundleID)\""), req.contains("anchor apple generic"), req.contains("certificate leaf[subject.OU] = \"\(impTeamID)\"") else { throw UpdateError(msg: "unexpected signing identity") }
        if fm.fileExists(atPath: impAppURL.path) { _ = try fm.replaceItemAt(impAppURL, withItemAt: newApp) } else { try fm.moveItem(at: newApp, to: impAppURL) }
    } catch let e as UpdateError { return e.msg } catch { return "swap failed: \(error.localizedDescription)" }
    let localBin = homeURL.appendingPathComponent(".local/bin")
    if fm.fileExists(atPath: localBin.path) { _ = runCmd("/bin/ln", ["-sf", impAppURL.appendingPathComponent("Contents/MacOS/Imp").path, localBin.appendingPathComponent("Imp").path]) }
    _ = runCmd(lsregisterPath, ["-f", impAppURL.path])
    return nil
}

func maybeUpdateAndReopen(_ paths: [String]) {
    guard canAutoUpdate(), isCheckDue() else { return }
    touchCheckCache()
    guard let latest = latestReleaseVersion(timeout: 2), isNewer(latest, than: impVersion), installRelease() == nil else { return }
    let exe = impAppURL.appendingPathComponent("Contents/MacOS/Imp").path
    var env = ProcessInfo.processInfo.environment; env["IMP_NO_UPDATE"] = "1"
    execve(exe, ([exe, "--open"] + paths).map { strdup($0) } + [nil], env.map { strdup("\($0.key)=\($0.value)") } + [nil])
    _exit(127)
}

func spawnBgUpdateIfDue() {
    guard canAutoUpdate(), isCheckDue() else { return }
    touchCheckCache()
    let p = Process(); p.executableURL = URL(fileURLWithPath: exePath(getpid())); p.arguments = ["--bg-update"]
    p.standardInput = FileHandle.nullDevice; p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
    try? p.run()
}

func checkAndInstallImpUpdate() -> String? {
    guard canAutoUpdate(), let latest = latestReleaseVersion(timeout: 5), isNewer(latest, than: impVersion), installRelease() == nil else { return nil }
    return latest
}

func runBgUpdate() -> Int32 {
    if let latest = checkAndInstallImpUpdate(), notifyAuthorized() { _ = notify("Imp updated to \(latest)", "Restart any long-running Imp processes to use the new version.") }
    return 0
}

func runUpdate() -> Int32 {
    if isDevSymlink() { print("Imp: \(impAppURL.path) is a symlink (dev install); skipping update"); return 0 }
    touchCheckCache()
    guard let latest = latestReleaseVersion(timeout: 10) else { FileHandle.standardError.write("Imp: no GitHub release found\n".data(using: .utf8)!); return 1 }
    if !isNewer(latest, than: impVersion) { print("up to date (\(impVersion))"); return 0 }
    if let err = installRelease() { FileHandle.standardError.write("Imp: update failed: \(err)\n".data(using: .utf8)!); return 1 }
    print("updated to \(latest)")
    return 0
}
