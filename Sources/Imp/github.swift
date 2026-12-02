import AppKit
import Foundation
import Security

let defaultGitHubClientID = "Iv23liTxAEVOgcUsw1tV"
private let kcSvc = "com.answerdotai.imp.github", kcAcct = "oauth", tokenLock = NSLock()
func githubClientID() -> String { let e = ProcessInfo.processInfo.environment["IMP_GITHUB_CLIENT_ID"] ?? ""; return e.isEmpty ? defaultGitHubClientID : e }

struct GitHubTokens: Codable, Sendable { var accessToken: String, refreshToken: String?, expiresAt: Date?, login: String? }
struct GHAsset: Decodable, Sendable { let name: String, url: String, browser_download_url: String }
struct GHRelease: Decodable, Sendable { let tag_name: String, assets: [GHAsset] }

private final class RedirectStripper: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ s: URLSession, task: URLSessionTask, willPerformHTTPRedirection r: HTTPURLResponse,
                    newRequest req: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        var next = req
        if next.url?.host != task.originalRequest?.url?.host { next.setValue(nil, forHTTPHeaderField: "Authorization") }
        completionHandler(next)
    }
}
private let ghSession = URLSession(configuration: .ephemeral, delegate: RedirectStripper(), delegateQueue: nil)

private func kcQuery(_ extra: [String: Any] = [:]) -> CFDictionary {
    var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: kcSvc, kSecAttrAccount as String: kcAcct]
    extra.forEach { q[$0.key] = $0.value }
    return q as CFDictionary
}
func loadGitHubTokens() -> GitHubTokens? {
    var item: CFTypeRef?
    guard SecItemCopyMatching(kcQuery([kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]), &item) == errSecSuccess,
          let data = item as? Data else { return nil }
    return try? JSONDecoder().decode(GitHubTokens.self, from: data)
}
func saveGitHubTokens(_ tokens: GitHubTokens) {
    guard let data = try? JSONEncoder().encode(tokens) else { return }
    if SecItemUpdate(kcQuery(), [kSecValueData as String: data] as CFDictionary) == errSecItemNotFound {
        _ = SecItemAdd(kcQuery([kSecValueData as String: data, kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock]), nil)
    }
}
func deleteGitHubTokens() { _ = SecItemDelete(kcQuery()) }

private func httpSync(_ url: URL, method: String = "GET", headers: [String: String] = [:], body: Data? = nil, timeout: TimeInterval = 20) -> (Int, Data, String?) {
    var req = URLRequest(url: url, timeoutInterval: timeout)
    req.httpMethod = method; req.httpBody = body; req.setValue("Imp/\(impVersion)", forHTTPHeaderField: "User-Agent")
    headers.forEach { req.setValue($0.value, forHTTPHeaderField: $0.key) }
    let sem = DispatchSemaphore(value: 0), res = Box<(Int, Data, String?)>((0, Data(), nil))
    ghSession.dataTask(with: req) { d, r, e in res.v = ((r as? HTTPURLResponse)?.statusCode ?? 0, d ?? Data(), e?.localizedDescription); sem.signal() }.resume()
    sem.wait()
    return res.v
}

private func postForm(_ urlStr: String, _ pairs: [(String, String)]) -> [String: Any]? {
    var cs = CharacterSet.urlQueryAllowed; cs.remove(charactersIn: "&=+")
    let body = Data(pairs.map { "\($0.0)=\($0.1.addingPercentEncoding(withAllowedCharacters: cs) ?? $0.1)" }.joined(separator: "&").utf8)
    let (code, data, _) = httpSync(URL(string: urlStr)!, method: "POST",
        headers: ["Accept": "application/json", "Content-Type": "application/x-www-form-urlencoded"], body: body)
    return code == 200 ? try? JSONSerialization.jsonObject(with: data) as? [String: Any] : nil
}

func validAccessToken(forceRefresh: Bool = false) -> String? {
    tokenLock.lock(); defer { tokenLock.unlock() }
    guard let cur = loadGitHubTokens() else { return nil }
    if !forceRefresh, cur.expiresAt.map({ $0.timeIntervalSinceNow > 60 }) ?? true { return cur.accessToken }
    guard let rt = cur.refreshToken, !rt.isEmpty, !githubClientID().isEmpty,
          let j = postForm("https://github.com/login/oauth/access_token", [("client_id", githubClientID()), ("grant_type", "refresh_token"), ("refresh_token", rt)]),
          let at = j["access_token"] as? String else { return forceRefresh ? nil : cur.accessToken }
    let exp = (j["expires_in"] as? Double).map { Date().addingTimeInterval($0) }
    saveGitHubTokens(GitHubTokens(accessToken: at, refreshToken: (j["refresh_token"] as? String) ?? rt, expiresAt: exp, login: cur.login))
    return at
}

private func ghAPI(_ url: URL, accept: String, timeout: TimeInterval = 20) -> (Int, Data, String?) {
    func call(_ tok: String?) -> (Int, Data, String?) {
        var h = ["Accept": accept, "X-GitHub-Api-Version": "2022-11-28"]; if let tok { h["Authorization"] = "Bearer \(tok)" }
        return httpSync(url, headers: h, timeout: timeout)
    }
    let tok = validAccessToken(), r = call(tok)
    if r.0 == 401, tok != nil, let ref = validAccessToken(forceRefresh: true) { return call(ref) }
    return r
}

func ghRawFile(repo: String, path: String) -> Data? {
    guard let u = URL(string: "https://api.github.com/repos/\(repo)/contents/\(path)") else { return nil }
    let (c, d, _) = ghAPI(u, accept: "application/vnd.github.raw+json"); return c == 200 ? d : nil
}
func ghLatestRelease(repo: String) -> GHRelease? {
    guard let u = URL(string: "https://api.github.com/repos/\(repo)/releases/latest") else { return nil }
    let (c, d, _) = ghAPI(u, accept: "application/vnd.github+json"); return c == 200 ? try? JSONDecoder().decode(GHRelease.self, from: d) : nil
}
func ghDownloadAsset(_ asset: GHAsset, to dest: URL) -> String? {
    let authed = validAccessToken() != nil
    guard let u = URL(string: authed ? asset.url : asset.browser_download_url) else { return "invalid asset url" }
    let (c, d, e) = authed ? ghAPI(u, accept: "application/octet-stream", timeout: 120) : httpSync(u, timeout: 120)
    guard c == 200 else { return e ?? "HTTP \(c) downloading \(asset.name)" }
    do { try d.write(to: dest); return nil } catch { return error.localizedDescription }
}
func ghCurrentUser(token: String) -> String? {
    let (c, d, _) = httpSync(URL(string: "https://api.github.com/user")!, headers: ["Accept": "application/vnd.github+json", "Authorization": "Bearer \(token)"])
    return c == 200 ? (try? JSONSerialization.jsonObject(with: d) as? [String: Any])?["login"] as? String : nil
}

@MainActor func startGitHubDeviceFlow(onDone: @escaping @MainActor (String?) -> Void) {
    let cid = githubClientID()
    guard !cid.isEmpty else { onDone("GitHub App Client ID not configured (set IMP_GITHUB_CLIENT_ID)."); return }
    DispatchQueue.global().async {
        guard let j = postForm("https://github.com/login/device/code", [("client_id", cid)]),
              let dc = j["device_code"] as? String, let uc = j["user_code"] as? String, let uri = j["verification_uri"] as? String else {
            DispatchQueue.main.async { onDone("GitHub device flow failed.") }; return
        }
        let interval = Box((j["interval"] as? Double) ?? 5), expires = Date().addingTimeInterval((j["expires_in"] as? Double) ?? 900), cancelled = Box(false)
        DispatchQueue.main.async {
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(uc, forType: .string)
            if let u = URL(string: uri) { NSWorkspace.shared.open(u) }
            let codeLbl = NSTextField(labelWithString: uc); codeLbl.font = .monospacedSystemFont(ofSize: 26, weight: .bold); codeLbl.alignment = .center
            let hint = NSTextField(wrappingLabelWithString: "Code copied to clipboard. Paste it at \(uri) to authorize Imp.")
            hint.font = .systemFont(ofSize: 12); hint.textColor = .secondaryLabelColor; hint.alignment = .center
            let cancelBtn = NSButton(title: "Cancel", target: nil, action: nil); cancelBtn.keyEquivalent = "\u{1b}"
            let stack = NSStackView(views: [codeLbl, hint, cancelBtn])
            stack.orientation = .vertical; stack.spacing = 12; stack.alignment = .centerX; stack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 16, right: 20)
            stack.translatesAutoresizingMaskIntoConstraints = true
            let panel = makePanel("Sign in to GitHub", stack, w: 380, h: 170, frame: nil)
            let finish: @MainActor (String?) -> Void = { msg in
                guard !cancelled.v else { return }; cancelled.v = true; panel.delegate = nil; panel.close(); onDone(msg)
            }
            let act = ClosureTarget { finish(nil) }
            cancelBtn.target = act; cancelBtn.action = #selector(ClosureTarget.fire); panel.delegate = act
            objc_setAssociatedObject(panel, &closureKey, act, .OBJC_ASSOCIATION_RETAIN)
            NSApplication.shared.activate(ignoringOtherApps: true); panel.makeKeyAndOrderFront(nil)
            DispatchQueue.global().async {
                while !cancelled.v && Date() < expires {
                    Thread.sleep(forTimeInterval: interval.v); if cancelled.v { return }
                    guard let pj = postForm("https://github.com/login/oauth/access_token",
                        [("client_id", cid), ("device_code", dc), ("grant_type", "urn:ietf:params:oauth:grant-type:device_code")]) else { continue }
                    if let at = pj["access_token"] as? String {
                        let exp = (pj["expires_in"] as? Double).map { Date().addingTimeInterval($0) }
                        saveGitHubTokens(GitHubTokens(accessToken: at, refreshToken: pj["refresh_token"] as? String, expiresAt: exp, login: ghCurrentUser(token: at)))
                        DispatchQueue.main.async { finish(nil) }; return
                    }
                    if pj["error"] as? String == "slow_down" { interval.v += 5 }
                    else if let e = pj["error"] as? String, e != "authorization_pending" { DispatchQueue.main.async { finish("GitHub sign-in: \(e)") }; return }
                }
                if !cancelled.v { DispatchQueue.main.async { finish("GitHub sign-in timed out.") } }
            }
        }
    }
}

nonisolated(unsafe) var closureKey: UInt8 = 0
@MainActor final class ClosureTarget: NSObject, NSWindowDelegate {
    let fn: @MainActor () -> Void
    init(_ fn: @escaping @MainActor () -> Void) { self.fn = fn }
    @objc func fire() { fn() }
    func windowWillClose(_ n: Notification) { fn() }
}
