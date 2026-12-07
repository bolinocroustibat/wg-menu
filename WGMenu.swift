import Cocoa
import UserNotifications

// WGMenu: a tiny menu bar app to bring WireGuard tunnels up and down with
// wg-quick. Every menu entry is independent, so any number of tunnels can be
// up at the same time.

// ---- Configuration --------------------------------------------------------
//
// The tunnel list lives in ~/.config/wgmenu/tunnels.conf (re-read every time
// the menu opens, no rebuild needed). One menu entry per line; several tunnel
// names on the same line are brought up together, in order, and down in
// reverse order. Lines starting with # are comments.
//
// The menu bar shows a short label for each tunnel that is up. By default it
// is the initials of the dash-separated parts (work-git -> WG); write
// name:label to choose it. Example:
//
//     work:WRK work-git:git
//     home
//
// If the file does not exist, it is created with one entry per *.conf file
// found in the WireGuard config directories (see confDirs).

struct Group {
    let tunnels: [String]   // bring-up order; bring-down uses the reverse order
    var title: String { tunnels.joined(separator: " + ") }
}

let configURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".config/wgmenu/tunnels.conf")

let searchPath = "/opt/zerobrew/bin:/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

func findBinary(_ name: String) -> String {
    for dir in ["/opt/zerobrew/bin", "/opt/homebrew/bin", "/usr/local/bin"] {
        let p = "\(dir)/\(name)"
        if FileManager.default.isExecutableFile(atPath: p) { return p }
    }
    return "/opt/homebrew/bin/\(name)"
}

let wgQuick = findBinary("wg-quick")
let wg = findBinary("wg")

// Directories searched for <tunnel>.conf files, highest priority first
// (same order as wg-quick, plus the Homebrew/zerobrew prefixes).
let confDirs = ["/etc/wireguard", "/usr/local/etc/wireguard",
                "/opt/homebrew/etc/wireguard", "/opt/zerobrew/etc/wireguard"]

// Tunnel name -> full path of its .conf file. The first directory wins on duplicates.
// Unreadable directories (e.g. a root-only /etc/wireguard) are skipped.
func tunnelPaths() -> [String: String] {
    var out: [String: String] = [:]
    for dir in confDirs {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
        for f in files where f.hasSuffix(".conf") {
            let name = String(f.dropLast(5))
            if out[name] == nil { out[name] = "\(dir)/\(f)" }
        }
    }
    return out
}

func availableTunnels() -> [String] { tunnelPaths().keys.sorted() }

// What wg-quick gets: the full .conf path when known (works whatever the directory
// and whichever wg-quick is installed), otherwise the bare name (wg-quick searches).
func wgQuickTarget(_ tunnel: String) -> String {
    tunnelPaths()[tunnel].map { "'\($0)'" } ?? tunnel
}

// Menu bar label of each tunnel, filled by loadGroups()
var labels: [String: String] = [:]

// Default label: initials of the dash/underscore/dot-separated parts, uppercased
func initials(_ name: String) -> String {
    name.split(whereSeparator: { "-_.".contains($0) }).compactMap { $0.first }.map(String.init)
        .joined().uppercased()
}

// Reads the menu entries from the config file, creating it on first launch
func loadGroups() -> [Group] {
    if !FileManager.default.fileExists(atPath: configURL.path) {
        let header = """
        # WGMenu: one menu entry per line.
        # Several tunnels on the same line are brought up together (in order).
        # Tunnel names are .conf file names without .conf, looked up in:
        # \(confDirs.joined(separator: ", "))
        # Menu bar label: initials by default (work-git -> WG), or name:label.

        """
        try? FileManager.default.createDirectory(at: configURL.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? (header + availableTunnels().joined(separator: "\n") + "\n")
            .write(to: configURL, atomically: true, encoding: .utf8)
    }
    let text = (try? String(contentsOf: configURL, encoding: .utf8)) ?? ""
    // Only keep safe names: they end up in a root shell command
    let valid = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_+.-"))
    var custom: [String: String] = [:]
    var groups: [Group] = text.split(separator: "\n").compactMap { line in
        let l = line.trimmingCharacters(in: .whitespaces)
        if l.isEmpty || l.hasPrefix("#") { return nil }
        var names: [String] = []
        for token in l.split(whereSeparator: { $0 == " " || $0 == "\t" }) {
            let parts = token.split(separator: ":", maxSplits: 1).map(String.init)
            guard let name = parts.first, name.unicodeScalars.allSatisfy(valid.contains) else { continue }
            names.append(name)
            if parts.count == 2 { custom[name] = parts[1] }
        }
        return names.isEmpty ? nil : Group(tunnels: names)
    }
    // Tunnels found on disk but not listed in the file get their own entry
    let listed = Set(groups.flatMap { $0.tunnels })
    groups += availableTunnels().filter { !listed.contains($0) }.map { Group(tunnels: [$0]) }

    // Labels: custom ones first, then initials; full name if initials would clash
    let all = groups.flatMap { $0.tunnels }
    var used = Set(custom.values)
    var result = custom
    for t in all where result[t] == nil {
        let i = initials(t)
        let label = (i.isEmpty || used.contains(i) || all.filter({ initials($0) == i }).count > 1) ? t : i
        result[t] = label
        used.insert(label)
    }
    labels = result
    return groups
}

// ---- Shell helpers --------------------------------------------------------

// Askpass helper: password dialog used when Touch ID is cancelled or unavailable
let askpassPath: String = {
    let path = NSTemporaryDirectory() + "wgmenu-askpass.sh"
    let script = """
    #!/bin/sh
    exec /usr/bin/osascript -e 'text returned of (display dialog "WGMenu : mot de passe administrateur" default answer "" with hidden answer with title "WGMenu" with icon caution)'
    """
    try? script.write(toFile: path, atomically: true, encoding: .utf8)
    try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
    return path
}()

func run(_ exe: String, _ args: [String], env extra: [String: String] = [:]) -> (status: Int32, output: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    var env = ProcessInfo.processInfo.environment
    env["PATH"] = searchPath   // wg-quick needs bash 4+ and wg from the package manager
    for (k, v) in extra { env[k] = v }
    p.environment = env
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
}

// sudo -A: Touch ID through pam_tid, otherwise password through the askpass helper
func sudo(_ shellCommand: String) -> (status: Int32, output: String) {
    run("/usr/bin/sudo", ["-A", "/bin/sh", "-c", "export PATH=\(searchPath); \(shellCommand)"],
        env: ["SUDO_ASKPASS": askpassPath])
}

// ---- Status detection (no root needed) -------------------------------------

// Addresses declared in <tunnel>.conf
func addresses(of tunnel: String) -> Set<String> {
    guard let path = tunnelPaths()[tunnel],
          let conf = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
    var out = Set<String>()
    for line in conf.split(separator: "\n") {
        let parts = line.split(separator: "=", maxSplits: 1)
        guard parts.count == 2,
              parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "address" else { continue }
        for a in parts[1].split(separator: ",") {
            let ip = a.trimmingCharacters(in: .whitespaces).split(separator: "/").first.map(String.init) ?? ""
            if !ip.isEmpty { out.insert(ip.lowercased()) }
        }
    }
    return out
}

// IP addresses currently assigned to utunN interfaces
func utunAddresses() -> Set<String> {
    let r = run("/sbin/ifconfig", [])
    var out = Set<String>()
    var inUtun = false
    for line in r.output.split(separator: "\n") {
        if !line.hasPrefix("\t") && !line.hasPrefix(" ") {   // interface header line
            inUtun = line.hasPrefix("utun")
            continue
        }
        guard inUtun else { continue }
        let f = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
        if f.count >= 2, f[0] == "inet" || f[0] == "inet6" {
            out.insert(f[1].split(separator: "%").first.map { String($0).lowercased() } ?? "")
        }
    }
    return out
}

// A tunnel is up when one of its addresses is assigned to a utun interface
func readActive(_ groups: [Group]) -> Set<String> {
    let live = utunAddresses()
    return Set(groups.flatMap { $0.tunnels }.filter { !addresses(of: $0).isDisjoint(with: live) })
}

// ---- App ---------------------------------------------------------------------

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    var item: NSStatusItem!
    var groups: [Group] = []
    var active = Set<String>()
    var statusKnown = false                            // no notification for the initial state
    let queue = DispatchQueue(label: "wgmenu.queue")   // serializes wg-quick calls

    func applicationDidFinishLaunching(_ n: Notification) {
        NSApp.setActivationPolicy(.accessory)          // no Dock icon
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert]) { _, _ in }
        groups = loadGroups()
        refresh()
        Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.refresh() }
    }

    var allTunnels: [String] {
        var seen = Set<String>()
        return groups.flatMap { $0.tunnels }.filter { seen.insert($0).inserted }
    }

    // Single entry point for status changes: updates the icon and notifies
    // about tunnels that came up or went down since the last check.
    func setActive(_ names: Set<String>) {
        let wentUp = allTunnels.filter { names.contains($0) && !active.contains($0) }
        let wentDown = allTunnels.filter { active.contains($0) && !names.contains($0) }
        let notify = statusKnown
        active = names
        statusKnown = true
        updateIcon()
        guard notify, !(wentUp.isEmpty && wentDown.isEmpty) else { return }
        var lines: [String] = []
        if !wentUp.isEmpty { lines.append("Connecté : " + wentUp.joined(separator: ", ")) }
        if !wentDown.isEmpty { lines.append("Déconnecté : " + wentDown.joined(separator: ", ")) }
        let up = allTunnels.filter(names.contains)
        let content = UNMutableNotificationContent()
        content.title = "WireGuard"
        content.body = lines.joined(separator: "\n")
        content.subtitle = up.isEmpty ? "Aucun tunnel actif" : "Actifs : " + up.joined(separator: ", ")
        content.threadIdentifier = "wgmenu"
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    // Show banners even though the app counts as "frontmost" while its menu is open
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .list])
    }

    func refresh() {
        let g = groups
        queue.async {
            let names = readActive(g)
            DispatchQueue.main.async { self.setActive(names) }
        }
    }

    // Nothing up: standard menu bar shield (white/black, follows the system).
    // Something up: red filled shield + red labels. The red image is not a
    // template, otherwise the menu bar would recolor it.
    func updateIcon() {
        guard let button = item.button else { return }
        let up = allTunnels.filter(active.contains)
        button.imagePosition = .imageLeading
        button.imageHugsTitle = true                   // no gap between icon and labels
        button.toolTip = up.isEmpty ? "WireGuard : aucun tunnel" : "WireGuard : " + up.joined(separator: ", ")

        if up.isEmpty {
            let img = NSImage(systemSymbolName: "lock.shield", accessibilityDescription: "WireGuard")
            img?.isTemplate = true
            button.image = img
            button.title = ""
            return
        }
        let red = NSColor.systemRed
        let img = NSImage(systemSymbolName: "lock.shield.fill", accessibilityDescription: "WireGuard")?
            .withSymbolConfiguration(.init(paletteColors: [red]))
        img?.isTemplate = false
        button.image = img
        button.attributedTitle = NSAttributedString(
            string: up.map { labels[$0] ?? $0 }.joined(separator: " "),
            attributes: [.foregroundColor: red,
                         .font: NSFont.systemFont(ofSize: NSFont.systemFontSize - 1, weight: .semibold)])
    }

    // ---- Menu ----

    func menuNeedsUpdate(_ menu: NSMenu) {
        groups = loadGroups()                          // pick up config edits
        setActive(readActive(groups))
        menu.removeAllItems()

        if groups.isEmpty {
            let empty = NSMenuItem(title: "Aucun tunnel configuré", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        }
        for (i, g) in groups.enumerated() {
            let upCount = g.tunnels.filter(active.contains).count
            let mi = NSMenuItem(title: g.title, action: #selector(toggle(_:)), keyEquivalent: "")
            mi.target = self
            mi.tag = i
            mi.state = upCount == g.tunnels.count ? .on : (upCount > 0 ? .mixed : .off)
            menu.addItem(mi)
        }

        menu.addItem(.separator())
        let header = NSMenuItem(title: "Connecté :", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        let up = allTunnels.filter(active.contains)
        for t in up.isEmpty ? ["aucun"] : up.map({ "● \($0)" }) {
            let mi = NSMenuItem(title: "  \(t)", action: nil, keyEquivalent: "")
            mi.isEnabled = false
            menu.addItem(mi)
        }

        menu.addItem(.separator())
        let show = NSMenuItem(title: "Statut (wg show)…", action: #selector(showStatus), keyEquivalent: "")
        show.target = self
        menu.addItem(show)
        let edit = NSMenuItem(title: "Modifier la liste des tunnels…", action: #selector(editConfig), keyEquivalent: ",")
        edit.target = self
        menu.addItem(edit)
        menu.addItem(NSMenuItem(title: "Quitter", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    // Brings a group up (only its missing tunnels) or, if fully up, brings it down.
    // Other groups are never touched, so several groups can be up at once.
    @objc func toggle(_ sender: NSMenuItem) {
        guard sender.tag < groups.count else { return }
        let g = groups[sender.tag]
        let current = active
        let fullyUp = g.tunnels.allSatisfy(current.contains)
        let cmds = fullyUp
            ? g.tunnels.reversed().filter(current.contains).map { "\(wgQuick) down \(wgQuickTarget($0))" }
            : g.tunnels.filter { !current.contains($0) }.map { "\(wgQuick) up \(wgQuickTarget($0))" }
        guard !cmds.isEmpty else { return }
        let all = groups
        queue.async {
            // A single sudo call, so a single Touch ID prompt for the whole group
            let r = sudo(cmds.joined(separator: " && "))
            let names = readActive(all)
            DispatchQueue.main.async {
                self.setActive(names)
                if r.status != 0 && !r.output.contains("-128") {   // -128 = user cancelled
                    self.alert("Erreur WireGuard", r.output)
                }
            }
        }
    }

    @objc func showStatus() {
        queue.async {
            let r = sudo("\(wg) show")
            DispatchQueue.main.async {
                self.alert("wg show", r.output.isEmpty ? "(aucun tunnel actif)" : r.output)
            }
        }
    }

    @objc func editConfig() {
        _ = loadGroups()                               // make sure the file exists
        _ = run("/usr/bin/open", ["-t", configURL.path])   // default text editor
    }

    func alert(_ title: String, _ text: String) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.runModal()
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
