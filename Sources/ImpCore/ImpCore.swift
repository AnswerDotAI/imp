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

public struct MenuItemSpec: Codable, Sendable, Equatable {
    public var id: String?, title: String?, enabled: Bool?, checked: Bool?, sep: Bool?, items: [MenuItemSpec]?
    public init(id: String? = nil, title: String? = nil, enabled: Bool? = nil, checked: Bool? = nil, sep: Bool? = nil, items: [MenuItemSpec]? = nil) {
        self.id = id; self.title = title; self.enabled = enabled; self.checked = checked; self.sep = sep; self.items = items
    }
}

public struct MenuSpec: Codable, Sendable, Equatable {
    public var title: String?; public var items: [MenuItemSpec]
    public init(title: String? = nil, items: [MenuItemSpec] = []) { self.title = title; self.items = items }
}

public struct CatalogEntry: Codable, Sendable, Equatable {
    public var repo: String; public var name: String?, description: String?
    public init(from d: Decoder) throws {
        if let s = try? d.singleValueContainer().decode(String.self) { repo = s; return }
        let c = try d.container(keyedBy: CodingKeys.self)
        repo = try c.decode(String.self, forKey: .repo); name = try c.decodeIfPresent(String.self, forKey: .name); description = try c.decodeIfPresent(String.self, forKey: .description)
    }
}

public struct CatalogSpec: Codable, Sendable, Equatable { public var name: String?; public var repos: [CatalogEntry] }

public struct PluginManifest: Codable, Sendable, Equatable {
    public var id: String, name: String, kind: String; public var description: String?
    public var asset: String?, sha256: String?, bin: String?, args: [String]?, install: String?, uninstall: String?, permissions: [String]?
}

public struct InstalledPlugin: Codable, Sendable, Equatable {
    public var repo: String, version: String, enabled: Bool, manifest: PluginManifest, installedAt: Int?
    public init(repo: String, version: String, enabled: Bool = true, manifest: PluginManifest, installedAt: Int? = nil) {
        self.repo = repo; self.version = version; self.enabled = enabled; self.manifest = manifest; self.installedAt = installedAt
    }
}

public struct ImpConfig: Codable, Sendable, Equatable {
    public var catalogs: [String], installed: [String: InstalledPlugin]
    public init(catalogs: [String] = [], installed: [String: InstalledPlugin] = [:]) { self.catalogs = catalogs; self.installed = installed }
}

public func expandAsset(_ template: String, tag: String) -> String {
    let ver = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
    return template.replacingOccurrences(of: "{tag}", with: tag).replacingOccurrences(of: "{version}", with: ver)
}

public func parseSha256Sums(_ text: String, asset: String) -> String? {
    for line in text.split(whereSeparator: \.isNewline) {
        let p = line.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
        guard p.count == 2, p[0].count == 64, p[0].allSatisfy(\.isHexDigit) else { continue }
        var name = String(p[1]).trimmingCharacters(in: .whitespaces)
        if name.hasPrefix("*") { name.removeFirst() }
        if name.hasPrefix("./") { name.removeFirst(2) }
        if name == asset { return String(p[0]).lowercased() }
    }
    return nil
}

public func normalizeRepo(_ raw: String) -> String? {
    var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    for pre in ["https://github.com/", "http://github.com/", "github.com/"] where s.hasPrefix(pre) { s.removeFirst(pre.count); break }
    while s.hasSuffix("/") { s.removeLast() }
    if s.hasSuffix(".git") { s.removeLast(4) }
    let p = s.split(separator: "/").map(String.init)
    guard p.count == 2, p.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains(where: \.isWhitespace) }) else { return nil }
    return "\(p[0])/\(p[1])"
}
