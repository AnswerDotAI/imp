import AppKit
import Foundation
import ImpCore

@MainActor private let monoFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)

func scriptEnv() -> [String: String] {
    var env = ProcessInfo.processInfo.environment
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    let cur = (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").map(String.init)
    env["PATH"] = (cur + ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"].filter { !cur.contains($0) }).joined(separator: ":")
    return env
}

@MainActor final class ScriptRunner: NSObject, NSWindowDelegate {
    let path: String, cmd: [String], panel: NSPanel, tv: NSTextView
    let status: NSTextField, cancelBtn: NSButton, runBtn: NSButton
    var proc: Process?, exitCode: Int32 = 1, done = false

    init(path: String, text: String) {
        self.path = path; self.cmd = parseShebang(text)
        let header = NSTextField(labelWithString: "\(path)  (\(cmd.joined(separator: " ")))")
        header.font = .systemFont(ofSize: 11); header.textColor = .secondaryLabelColor; header.lineBreakMode = .byTruncatingMiddle

        let sv = NSTextView.scrollableTextView()
        sv.setContentHuggingPriority(.defaultLow, for: .vertical); sv.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        tv = sv.documentView as! NSTextView
        tv.isEditable = false; tv.font = monoFont; tv.textContainerInset = NSSize(width: 8, height: 8); tv.string = text

        status = NSTextField(labelWithString: "Review before running with Imp's permissions.")
        status.font = .systemFont(ofSize: 11); status.textColor = .secondaryLabelColor; status.setContentHuggingPriority(.defaultLow, for: .horizontal)
        cancelBtn = NSButton(title: "Cancel", target: nil, action: nil); cancelBtn.keyEquivalent = "\u{1b}"
        runBtn = NSButton(title: "Run", target: nil, action: nil); runBtn.keyEquivalent = "\r"

        let bar = NSStackView(views: [status, cancelBtn, runBtn])
        bar.orientation = .horizontal; bar.spacing = 8; bar.alignment = .centerY
        let root = NSStackView(views: [header, sv, bar])
        root.orientation = .vertical; root.spacing = 8; root.alignment = .leading; root.translatesAutoresizingMaskIntoConstraints = true
        root.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 12, right: 12)
        for v in [header, sv, bar] as [NSView] { v.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -24).isActive = true }

        panel = makePanel(URL(fileURLWithPath: path).lastPathComponent, root, w: 640, h: 420, frame: nil)
        panel.styleMask.insert(.resizable)
        super.init()
        cancelBtn.target = self; cancelBtn.action = #selector(onCancel)
        runBtn.target = self; runBtn.action = #selector(onRun)
        panel.delegate = self
    }

    @objc func onRun() {
        if done { NSApplication.shared.stopModal(withCode: .OK); return }
        runBtn.isEnabled = false; cancelBtn.title = "Stop"; status.stringValue = "Running..."; tv.string = ""
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: cmd[0]); p.arguments = Array(cmd.dropFirst()) + [path]
        p.environment = scriptEnv(); p.currentDirectoryURL = URL(fileURLWithPath: path).deletingLastPathComponent()
        p.standardOutput = pipe; p.standardError = pipe
        do { try p.run() } catch { append("Failed to start \(cmd[0]): \(error.localizedDescription)\n"); finished(127); return }
        proc = p; pipe.fileHandleForWriting.closeFile()
        let fh = pipe.fileHandleForReading
        DispatchQueue.global().async {
            while case let data = fh.availableData, !data.isEmpty {
                let s = String(decoding: data, as: UTF8.self)
                DispatchQueue.main.async { self.append(s) }
            }
            p.waitUntilExit()
            let code = p.terminationStatus
            DispatchQueue.main.async { self.finished(code) }
        }
    }

    @objc func onCancel() { if let p = proc, p.isRunning { p.terminate() } else { NSApplication.shared.stopModal(withCode: .cancel) } }
    func windowWillClose(_ n: Notification) { proc?.terminate(); NSApplication.shared.stopModal(withCode: done ? .OK : .cancel) }

    func append(_ s: String) {
        tv.textStorage?.append(NSAttributedString(string: s, attributes: [.font: monoFont, .foregroundColor: NSColor.textColor]))
        tv.scrollToEndOfDocument(nil)
    }

    func finished(_ code: Int32) {
        proc = nil; exitCode = code; done = true
        status.stringValue = code == 0 ? "Done." : "Exited with status \(code)."
        cancelBtn.isHidden = true; runBtn.title = "Close"; runBtn.isEnabled = true; runBtn.keyEquivalent = "\r"
    }

    func run() -> Int32 {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory); installEditMenu(); app.activate(ignoringOtherApps: true)
        let mon = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard e.keyCode == 53, self?.done == true else { return e }
            NSApplication.shared.stopModal(withCode: .OK); return nil
        }
        _ = app.runModal(for: panel)
        if let mon { NSEvent.removeMonitor(mon) }
        panel.delegate = nil; panel.close()
        return exitCode
    }
}

@MainActor func openScript(_ path: String) -> Int32 {
    do { let r = ScriptRunner(path: path, text: try String(contentsOfFile: path, encoding: .utf8)); return withExtendedLifetime(r) { r.run() } }
    catch { _ = alert("Cannot open script", "\(path)\n\n\(error.localizedDescription)", buttons: ["OK"]); return 1 }
}

@MainActor final class FinderDelegate: NSObject, NSApplicationDelegate {
    var handled = false
    func application(_ app: NSApplication, open urls: [URL]) {
        handled = true
        let paths = urls.map(\.path)
        if !paths.isEmpty { maybeUpdateAndReopen(paths) }
        var rc: Int32 = 0; for p in paths { rc = openScript(p) }
        exit(rc)
    }
    func applicationDidFinishLaunching(_ n: Notification) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            guard !self.handled else { return }
            let exe = exePath(getpid())
            execve(exe, [exe, "--tray"].map { strdup($0) } + [nil], ProcessInfo.processInfo.environment.map { strdup("\($0.key)=\($0.value)") } + [nil])
            _exit(127)
        }
    }
}

@MainActor func runFinderLaunch() -> Int32 {
    let app = NSApplication.shared; app.setActivationPolicy(.accessory)
    let del = FinderDelegate(); app.delegate = del
    withExtendedLifetime(del) { app.run() }
    return 0
}
