import AnswerUI
import Foundation
import ImpCore

struct ManagerState: Sendable {
    var version: String, status: String, statusErr: Bool, loginItem: Bool
    var busyRepo: String?, login: String?, pendingUpdate: String?, deviceFlow: DeviceFlowInfo?
    var catalogs: [String], installed: [String: InstalledPlugin], items: [CatalogItem], states: [String: String]
}

private let impIcons: [IconDef] = [
    IconDef("refresh-cw", #"<path d="M3 12a9 9 0 0 1 9-9 9.75 9.75 0 0 1 6.74 2.74L21 8"></path><path d="M21 3v5h-5"></path><path d="M21 12a9 9 0 0 1-9 9 9.75 9.75 0 0 1-6.74-2.74L3 16"></path><path d="M8 16H3v5"></path>"#),
    IconDef("download", #"<path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4"></path><polyline points="7 10 12 15 17 10"></polyline><line x1="12" x2="12" y1="15" y2="3"></line>"#),
    IconDef("trash", #"<path d="M3 6h18"></path><path d="M19 6v14c0 1-1 2-2 2H7c-1 0-2-1-2-2V6"></path><path d="M8 6V4c0-1 1-2 2-2h4c1 0 2 1 2 2v2"></path>"#),
    IconDef("rotate-cw", #"<path d="M21 12a9 9 0 1 1-9-9c2.52 0 4.93 1 6.74 2.74L21 8"></path><path d="M21 3v5h-5"></path>"#),
    IconDef("file-text", #"<path d="M15 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V7Z"></path><path d="M14 2v4a2 2 0 0 0 2 2h4"></path><path d="M10 9H8"></path><path d="M16 13H8"></path><path d="M16 17H8"></path>"#),
    IconDef("copy", #"<rect width="14" height="14" x="8" y="8" rx="2" ry="2"></rect><path d="M4 16c-1.1 0-2-.9-2-2V4c0-1.1.9-2 2-2h10c1.1 0 2 .9 2 2"></path>"#),
    IconDef("check", #"<path d="M20 6 9 17l-5-5"></path>"#),
    IconDef("external-link", #"<path d="M15 3h6v6"></path><path d="M10 14 21 3"></path><path d="M18 13v6a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V8a2 2 0 0 1 2-2h6"></path>"#),
    IconDef("plus", #"<path d="M5 12h14"></path><path d="M12 5v14"></path>"#),
    IconDef("log-out", #"<path d="M9 21H5a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h4"></path><polyline points="16 17 21 12 16 7"></polyline><line x1="21" x2="9" y1="12" y2="12"></line>"#),
    IconDef("key-round", #"<path d="M2.586 17.414A2 2 0 0 0 2 18.828V21a1 1 0 0 0 1 1h3a1 1 0 0 0 1-1v-1a1 1 0 0 1 1-1h1a1 1 0 0 0 1-1v-1a1 1 0 0 1 1-1h.172a2 2 0 0 0 1.414-.586l.814-.814a6.5 6.5 0 1 0-4-4z"></path><circle cx="16.5" cy="7.5" r=".5" fill="currentColor"></circle>"#),
    IconDef("x", #"<path d="M18 6 6 18"></path><path d="m6 6 12 12"></path>"#),
]

private let managerCSS = """
body { margin: 0; }
.shell { padding: 14px 16px; min-height: 100vh; box-sizing: border-box; }
.sect { font-size: 0.72rem; font-weight: 600; text-transform: uppercase; letter-spacing: 0.04em; opacity: 0.65; }
.row { display: flex; gap: 10px; align-items: center; justify-content: space-between; padding-top: 6px; border-top: 1px solid var(--color-border); }
.row:first-child { padding-top: 0; border-top: 0; }
.desc { font-size: 0.8rem; margin-top: 2px; overflow: hidden; text-overflow: ellipsis; }
.desc.err { color: var(--color-danger, #dc2626); opacity: 1; }
.code { font-size: 1.25rem; font-weight: 700; letter-spacing: 0.08em; user-select: all; }
.end { display: flex; justify-content: flex-end; }
"""

private func stateBadge(_ state: String?) -> (String, UITone) {
    switch state {
    case "running": ("Running", .success)
    case "restarting": ("Restarting", .warning)
    case "paused": ("Paused", .neutral)
    default: ("Stopped", .neutral)
    }
}

private func mergedItems(_ s: ManagerState) -> [CatalogItem] {
    var seen = Set<String>(), out = [CatalogItem]()
    for it in s.items { seen.insert(it.repo); out.append(it) }
    for p in s.installed.values.sorted(by: { $0.manifest.name < $1.manifest.name }) where !seen.contains(p.repo) {
        out.append(CatalogItem(repo: p.repo, catalog: "", name: p.manifest.name, description: p.manifest.description ?? "", manifest: p.manifest, error: nil))
    }
    return out
}

private func headerBar(_ s: ManagerState) -> FT {
    Cluster(justify: .between) {
        Cluster(gap: "0.5rem") {
            Strong("Imp")
            if !s.version.isEmpty { Badge("v\(s.version)", tone: .neutral) }
        }
        Cluster(gap: "0.35rem") {
            if let upd = s.pendingUpdate { Btn("Restart for v\(upd)", size: .sm).action("restartImp") }
            Btn(variant: .secondary, size: .sm) { Icon("download"); "Updates" }.action("update")
            IconBtn(Icon("refresh-cw"), label: "Refresh catalogs", size: .sm).action("refresh")
        }
    }
}

private func pluginRow(_ it: CatalogItem, inst: InstalledPlugin?, busy: Bool, anyBusy: Bool, state: String?) -> FT {
    let isPlugin = it.manifest?.kind == "plugin"
    return Div(id: "item-\(it.repo)", cls: "row") {
        Div(cls: "min-w-0 flex-1") {
            Cluster(gap: "0.4rem") {
                Strong(it.name)
                if let inst { Badge("v\(inst.version)", tone: .neutral) }
                if inst != nil, isPlugin {
                    let (lbl, tone) = stateBadge(state)
                    Badge(lbl, tone: tone)
                }
            }
            Div(it.error ?? (it.description.isEmpty ? it.repo : it.description), cls: "text-muted desc")
                .cls(it.error != nil ? "err" : nil)
        }
        Cluster(gap: "0.35rem", wrap: false) {
            if busy {
                Btn("Installing", variant: .secondary, size: .sm, busy: true, disabled: true)
            } else if let inst {
                if isPlugin { Switch(checked: inst.enabled, label: "Enable \(it.name)").action("toggle", ["id": inst.manifest.id]) }
                Group {
                    if isPlugin { IconBtn(Icon("file-text"), label: "View log", size: .sm).action("openLog", ["id": inst.manifest.id]) }
                    IconBtn(Icon("rotate-cw"), label: "Reinstall", size: .sm, disabled: anyBusy).action("install", ["repo": it.repo])
                    IconBtn(Icon("trash"), label: "Uninstall", size: .sm, tone: .danger).action("uninstall", ["id": inst.manifest.id])
                }
            } else if it.manifest != nil {
                Btn("Install", size: .sm, disabled: anyBusy).action("install", ["repo": it.repo])
            }
        }
    }
}

private func pluginsCard(_ s: ManagerState) -> FT {
    let byRepo = Dictionary(uniqueKeysWithValues: s.installed.values.map { ($0.repo, $0) })
    let items = mergedItems(s)
    return Card(gap: "0.6rem") {
        Cluster(justify: .between) {
            Span("Plugins & Tools", cls: "sect")
            if !items.isEmpty { Span("\(items.count)", cls: "text-muted") }
        }
        if items.isEmpty {
            Div(cls: "text-muted") { "No catalog items yet. Add a catalog repository below or run an "; Code(".impsh"); " setup script." }
        } else {
            Stack(gap: "0.5rem") {
                for it in items {
                    let inst = byRepo[it.repo]
                    pluginRow(it, inst: inst, busy: s.busyRepo == it.repo, anyBusy: s.busyRepo != nil, state: inst.flatMap { s.states[$0.manifest.id] })
                }
            }
        }
    }
}

private func githubCard(_ s: ManagerState) -> FT {
    Card(gap: "0.6rem") {
        Span("GitHub", cls: "sect")
        if let df = s.deviceFlow {
            Stack(gap: "0.5rem") {
                Cluster(justify: .between) {
                    Code(df.code, cls: "code")
                    Cluster(gap: "0.35rem") {
                        CopyBtn("Copy Code", copy: df.code, size: .sm, cmd: "copyText")
                        Btn(size: .sm) { Icon("external-link"); "Open GitHub" }.action("openURL", ["url": df.uri])
                    }
                }
                Cluster(justify: .between) {
                    Spinner("Waiting for browser approval…")
                    Btn("Cancel", variant: .secondary, size: .sm).action("cancelSignIn")
                }
            }
        } else if let login = s.login {
            Cluster(justify: .between) {
                Cluster(gap: "0.4rem") { Strong("@\(login)"); Badge("Connected", tone: .success) }
                Btn(variant: .secondary, size: .sm) { Icon("log-out"); "Sign out" }.action("signout")
            }
        } else {
            Cluster(justify: .between) {
                Span("Sign in to access private team catalogs and releases.", cls: "text-muted")
                Btn(size: .sm) { Icon("key-round"); "Sign in" }.action("signin")
            }
        }
    }
}

private func catalogsCard(_ s: ManagerState) -> FT {
    Card(gap: "0.6rem") {
        Span("General & Catalogs", cls: "sect")
        SummaryList {
            SummaryRow("Launch at Login", Switch(checked: s.loginItem, label: "Launch at Login").action("toggleLogin"), valueCls: "end")
        }
        Form(id: "cat-form") {
            Group {
                Input(name: "repo", placeholder: "owner/repo (e.g. AnswerDotAI/imp-catalog)", cls: "flex-1").id("cat-input").preserveValue().clearOnSubmit()
                Btn(variant: .secondary, size: .sm, type: "submit") { Icon("plus"); "Add" }
            }.style("width:100%")
        }.action("addCatalog")
        if !s.catalogs.isEmpty {
            Cluster(gap: "0.4rem") {
                for c in s.catalogs {
                    Group {
                        Affix(c)
                        IconBtn(Icon("x", size: 12), label: "Remove \(c)", size: .sm).action("removeCatalog", ["repo": c])
                    }
                }
            }
        }
    }
}

func renderManagerBody(_ s: ManagerState) -> FT {
    Theme(space: "0.5rem", text: "0.875rem", cls: "shell") {
        Stack(gap: "0.75rem") {
            headerBar(s)
            if !s.status.isEmpty {
                Alert(s.status, tone: s.statusErr ? .danger : .info, dismissible: true, dismissAttrs: ["data-cmd": "clearStatus"])
            }
            pluginsCard(s)
            githubCard(s)
            catalogsCard(s)
        }
    }
}

func renderManagerPage(_ s: ManagerState) -> String {
    AnswerUIPage(title: "Imp", extraCSS: managerCSS, bridgeHandler: "imp", sprites: impIcons) {
        renderManagerBody(s)
    }.render()
}
