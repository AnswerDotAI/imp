import Foundation

/// Parse a `#!` shebang from the first line of a script, defaulting to `/bin/bash`.
public func parseShebang(_ text: String) -> [String] {
    let first = text.prefix { !$0.isNewline }
    guard first.hasPrefix("#!") else { return ["/bin/bash"] }
    let parts = first.dropFirst(2).split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
    return parts.isEmpty ? ["/bin/bash"] : parts
}

/// Compare dotted numeric version strings (ignoring an optional leading `v`).
public func isNewer(_ remote: String, than local: String) -> Bool {
    func parse(_ s: String) -> [Int]? {
        let parts = (s.hasPrefix("v") ? s.dropFirst() : s[...]).split(separator: ".").map { Int($0) }
        return !parts.isEmpty && parts.allSatisfy({ $0 != nil }) ? parts.compactMap { $0 } : nil
    }
    guard let r = parse(remote), let l = parse(local) else { return false }
    for i in 0..<max(r.count, l.count) {
        let rv = i < r.count ? r[i] : 0, lv = i < l.count ? l[i] : 0
        if rv != lv { return rv > lv }
    }
    return false
}

/// Extract the version string from a GitHub `/releases/tag/<tag>` URL.
public func parseReleaseTag(_ url: URL) -> String? {
    let comps = url.pathComponents
    guard let i = comps.firstIndex(of: "tag"), i + 1 < comps.count else { return nil }
    let tag = comps[i + 1]
    return tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
}
