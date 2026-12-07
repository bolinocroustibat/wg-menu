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
// is the initials of the dash-separated parts (work-git -> WG). Each tunnel
// can be written name, name:label, name:label:color or name::color (keeps the
// default label). Colors are names (red, orange, yellow, green, mint, teal,
// cyan, blue, indigo, purple, pink, brown, gray) or hex (#ff8800); default red.
// Example:
//
//     work:WRK:blue work-git::purple
//     home:HOME:#2ecc71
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

// Menu bar color of each tunnel, filled by loadGroups()
var colors: [String: NSColor] = [:]
let defaultColor = NSColor.systemRed
let staleColor = NSColor.systemOrange

// "blue", "#3366ff" or "3366ff" -> color (nil if not recognized)
func parseColor(_ s: String) -> NSColor? {
    let named: [String: NSColor] = [
        "red": .systemRed, "orange": .systemOrange, "yellow": .systemYellow, "green": .systemGreen,
        "mint": .systemMint, "teal": .systemTeal, "cyan": .systemCyan, "blue": .systemBlue,
        "indigo": .systemIndigo, "purple": .systemPurple, "pink": .systemPink,
        "brown": .systemBrown, "gray": .systemGray, "grey": .systemGray, "white": .white,
    ]
    if let c = named[s.lowercased()] { return c }
    let hex = s.hasPrefix("#") ? String(s.dropFirst()) : s
    guard hex.count == 6, let v = UInt32(hex, radix: 16) else { return nil }
    return NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                   blue: CGFloat(v & 0xFF) / 255, alpha: 1)
}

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
        # Color (default red): name:label:color or name::color, e.g. blue, green, #ff8800.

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
    var customColors: [String: NSColor] = [:]
    var groups: [Group] = text.split(separator: "\n").compactMap { line in
        let l = line.trimmingCharacters(in: .whitespaces)
        if l.isEmpty || l.hasPrefix("#") { return nil }
        var names: [String] = []
        for token in l.split(whereSeparator: { $0 == " " || $0 == "\t" }) {
            // name[:label[:color]], empty parts allowed (name::color)
            let parts = token.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            guard let name = parts.first, !name.isEmpty,
                  name.unicodeScalars.allSatisfy(valid.contains) else { continue }
            names.append(name)
            if parts.count >= 2, !parts[1].isEmpty { custom[name] = parts[1] }
            if parts.count == 3, let c = parseColor(parts[2]) { customColors[name] = c }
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
    colors = customColors
    return groups
}

// ---- Shell helpers --------------------------------------------------------

// Askpass helper: password dialog used when Touch ID is cancelled or unavailable
let askpassPath: String = {
    let path = NSTemporaryDirectory() + "wgmenu-askpass.sh"
    let script = """
    #!/bin/sh
    exec /usr/bin/osascript -e 'text returned of (display dialog "WGMenu: administrator password" default answer "" with hidden answer with title "WGMenu" with icon caution)'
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

// Values of a key (e.g. "Address", "AllowedIPs") in <tunnel>.conf, split on commas
func confValues(_ tunnel: String, _ key: String) -> [String] {
    guard let path = tunnelPaths()[tunnel],
          let conf = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
    var out: [String] = []
    for line in conf.split(separator: "\n") {
        let parts = line.split(separator: "=", maxSplits: 1)
        guard parts.count == 2,
              parts[0].trimmingCharacters(in: .whitespaces).lowercased() == key.lowercased() else { continue }
        out += parts[1].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
    return out
}

// Interface addresses of a tunnel, without prefix length
func addresses(of tunnel: String) -> Set<String> {
    Set(confValues(tunnel, "Address").compactMap { $0.split(separator: "/").first.map { $0.lowercased() } })
}

// utunN interface -> IP addresses assigned to it
func utunInterfaces() -> [String: Set<String>] {
    let r = run("/sbin/ifconfig", [])
    var out: [String: Set<String>] = [:]
    var current: String? = nil
    for line in r.output.split(separator: "\n") {
        if !line.hasPrefix("\t") && !line.hasPrefix(" ") {   // interface header line
            let name = String(line.prefix(while: { $0 != ":" }))
            current = name.hasPrefix("utun") ? name : nil
            continue
        }
        guard let iface = current else { continue }
        let f = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
        if f.count >= 2, f[0] == "inet" || f[0] == "inet6" {
            let ip = f[1].split(separator: "%").first.map { String($0).lowercased() } ?? ""
            out[iface, default: []].insert(ip)
        }
    }
    return out
}

// Active tunnels -> their utun interface. A tunnel is up when one of its
// addresses is assigned to a utun interface.
func readActive(_ groups: [Group]) -> [String: String] {
    let ifaces = utunInterfaces()
    var out: [String: String] = [:]
    for t in groups.flatMap({ $0.tunnels }) {
        let addrs = addresses(of: t)
        if let (iface, _) = ifaces.first(where: { !$0.value.isDisjoint(with: addrs) }) { out[t] = iface }
    }
    return out
}

// ---- Tunnel health (needs a read-only sudoers rule, see README) -------------

// utun interface -> most recent handshake among its peers (distantPast if none yet).
// nil when sudo refuses to run without a password (rule not installed).
func latestHandshakes() -> [String: Date]? {
    let r = run("/usr/bin/sudo", ["-n", wg, "show", "all", "latest-handshakes"])
    guard r.status == 0 else { return nil }
    var out: [String: Date] = [:]
    for line in r.output.split(separator: "\n") {
        let f = line.split(separator: "\t")
        guard f.count == 3, let ts = TimeInterval(f[2]) else { continue }
        let d = ts > 0 ? Date(timeIntervalSince1970: ts) : .distantPast
        out[String(f[0])] = max(out[String(f[0])] ?? .distantPast, d)
    }
    return out
}

// Per-interface details shown in the menu (read only when the menu opens)
struct Details {
    var endpoints: [String] = []
    var rx: Int64 = 0
    var tx: Int64 = 0
}

// utun interface -> peer endpoints and total traffic. Uses two read-only
// `wg show all ...` commands (never `dump`, which prints the private key).
func readDetails() -> [String: Details]? {
    let ep = run("/usr/bin/sudo", ["-n", wg, "show", "all", "endpoints"])
    let tr = run("/usr/bin/sudo", ["-n", wg, "show", "all", "transfer"])
    guard ep.status == 0, tr.status == 0 else { return nil }
    var out: [String: Details] = [:]
    for line in ep.output.split(separator: "\n") {           // iface  pubkey  endpoint
        let f = line.split(separator: "\t")
        guard f.count == 3, f[2] != "(none)" else { continue }
        out[String(f[0]), default: Details()].endpoints.append(String(f[2]))
    }
    for line in tr.output.split(separator: "\n") {           // iface  pubkey  rx  tx
        let f = line.split(separator: "\t")
        guard f.count == 4, let rx = Int64(f[2]), let tx = Int64(f[3]) else { continue }
        out[String(f[0]), default: Details()].rx += rx
        out[String(f[0]), default: Details()].tx += tx
    }
    return out
}

func formatBytes(_ n: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: n, countStyle: .binary)
}

func formatDuration(_ t: TimeInterval) -> String {
    let f = DateComponentsFormatter()
    f.unitsStyle = .abbreviated
    f.allowedUnits = t < 3600 ? [.minute, .second] : [.day, .hour, .minute]
    f.maximumUnitCount = 2
    return f.string(from: max(t, 0)) ?? "?"
}

// With PersistentKeepalive the handshake is renewed about every 2 minutes;
// past REJECT_AFTER_TIME (180 s) the session is dead.
let staleAfter: TimeInterval = 200
let graceAfterUp: TimeInterval = 30                    // time allowed for the first handshake

// ---- AllowedIPs conflicts -------------------------------------------------------

struct CIDR {
    let bytes: [UInt8]
    let prefix: Int
    let text: String

    init?(_ s: String) {
        let parts = s.split(separator: "/")
        guard let ip = parts.first.map(String.init) else { return nil }
        var v4 = in_addr(), v6 = in6_addr()
        if inet_pton(AF_INET, ip, &v4) == 1 {
            bytes = withUnsafeBytes(of: &v4) { Array($0) }
        } else if inet_pton(AF_INET6, ip, &v6) == 1 {
            bytes = withUnsafeBytes(of: &v6) { Array($0) }
        } else { return nil }
        prefix = parts.count > 1 ? Int(parts[1]) ?? bytes.count * 8 : bytes.count * 8
        text = s
    }

    // Catch-all route: 0.0.0.0/0, ::/0, or the /1 halves wg-quick uses for them
    var isDefault: Bool { prefix <= 1 }

    func overlaps(_ o: CIDR) -> Bool {
        guard bytes.count == o.bytes.count else { return false }
        let p = min(prefix, o.prefix)
        for i in 0..<bytes.count where i * 8 < p {
            let bits = min(8, p - i * 8)
            let mask = UInt8(truncatingIfNeeded: 0xFF << (8 - bits))
            if bytes[i] & mask != o.bytes[i] & mask { return false }
        }
        return true
    }
}

// Routing conflicts between tunnels about to be brought up and the others.
// A catch-all next to specific routes is a normal split tunnel (the more specific
// route wins), so it is fine. Two catch-alls, or two overlapping specific ranges,
// are reported.
func conflicts(bringingUp new: [String], alreadyUp: [String]) -> [String] {
    var msgs: [String] = []
    let routes = Dictionary(uniqueKeysWithValues: (new + alreadyUp).map { t in
        (t, confValues(t, "AllowedIPs").compactMap(CIDR.init))
    })
    var checked = Set<String>()
    for n in new {
        for o in new + alreadyUp where o != n && !checked.contains(o) {
            for a in routes[n]! {
                for b in routes[o]! where a.overlaps(b) {
                    if a.isDefault && b.isDefault {
                        msgs.append("\(n) and \(o) both route all traffic (\(a.text), \(b.text))")
                    } else if !a.isDefault && !b.isDefault {
                        msgs.append("\(n) (\(a.text)) overlaps \(o) (\(b.text))")
                    }
                }
            }
        }
        checked.insert(n)
    }
    return msgs
}

// ---- App ---------------------------------------------------------------------

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    var item: NSStatusItem!
    var groups: [Group] = []
    var active = Set<String>()
    var handshakes: [String: Date] = [:]               // tunnel -> latest handshake
    var stale = Set<String>()                          // up but not answering
    var healthAvailable = true                         // false when the sudoers rule is missing
    var upSince: [String: Date] = [:]
    var upBeforeLaunch = Set<String>()                 // real start time unknown
    var ifaces: [String: String] = [:]                 // active tunnel -> utun interface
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

    // Reads interfaces and handshakes (call on the background queue)
    func readStatus(_ g: [Group]) -> (ifaces: [String: String], handshakes: [String: Date]?) {
        let ifaces = readActive(g)
        return (ifaces, ifaces.isEmpty ? [:] : latestHandshakes())
    }

    // Single entry point for status changes: updates the icon and notifies about
    // tunnels that came up, went down, stopped answering or recovered.
    func setStatus(_ status: (ifaces: [String: String], handshakes: [String: Date]?)) {
        let now = Date()
        let names = Set(status.ifaces.keys)
        let wentUp = allTunnels.filter { names.contains($0) && !active.contains($0) }
        let wentDown = allTunnels.filter { active.contains($0) && !names.contains($0) }
        for t in wentUp { upSince[t] = now }
        for t in wentDown { upSince[t] = nil }
        for t in names where upSince[t] == nil {
            upSince[t] = now
            if !statusKnown { upBeforeLaunch.insert(t) }
        }
        for t in wentDown { upBeforeLaunch.remove(t) }
        ifaces = status.ifaces

        healthAvailable = status.handshakes != nil
        handshakes = [:]
        var newStale = Set<String>()
        if let hs = status.handshakes {
            for (t, iface) in status.ifaces {
                let last = hs[iface] ?? .distantPast
                handshakes[t] = last
                if now.timeIntervalSince(last) > staleAfter,
                   now.timeIntervalSince(upSince[t] ?? now) > graceAfterUp { newStale.insert(t) }
            }
        }
        let wentStale = allTunnels.filter { newStale.contains($0) && !stale.contains($0) }
        let recovered = allTunnels.filter { stale.contains($0) && !newStale.contains($0) && names.contains($0) }

        let notify = statusKnown
        active = names
        stale = newStale
        statusKnown = true
        updateIcon()
        guard notify else { return }

        var lines: [String] = []
        if !wentUp.isEmpty { lines.append("Connected: " + wentUp.joined(separator: ", ")) }
        if !wentDown.isEmpty { lines.append("Disconnected: " + wentDown.joined(separator: ", ")) }
        if !wentStale.isEmpty { lines.append("Not responding: " + wentStale.map(describeStale).joined(separator: ", ")) }
        if !recovered.isEmpty { lines.append("Responding again: " + recovered.joined(separator: ", ")) }
        guard !lines.isEmpty else { return }
        let up = allTunnels.filter(names.contains)
        let content = UNMutableNotificationContent()
        content.title = "WireGuard"
        content.body = lines.joined(separator: "\n")
        content.subtitle = up.isEmpty ? "No active tunnel" : "Active: " + up.joined(separator: ", ")
        content.threadIdentifier = "wgmenu"
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    // "work (last handshake 5 min ago)" or "work (no handshake)"
    func describeStale(_ t: String) -> String {
        guard let last = handshakes[t], last != .distantPast else { return "\(t) (no handshake)" }
        let mins = Int(Date().timeIntervalSince(last) / 60)
        return "\(t) (last handshake \(mins) min ago)"
    }

    // Show banners even though the app counts as "frontmost" while its menu is open
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .list])
    }

    func refresh() {
        let g = groups
        queue.async {
            let status = self.readStatus(g)
            DispatchQueue.main.async { self.setStatus(status) }
        }
    }

    // Each tunnel's color (orange when it stopped answering)
    func color(of t: String) -> NSColor { stale.contains(t) ? staleColor : (colors[t] ?? defaultColor) }

    // Nothing up: standard menu bar shield (white/black, follows the system).
    // Something up: filled shield + one label per tunnel in the tunnel's color.
    // The shield takes the tunnels' color when they all share one (orange if any
    // stopped answering); with mixed colors it stays the standard menu bar color.
    // Labels are joined with "+". Stale labels also get a "!" so they stand out
    // whatever their color.
    // Colored images are not templates, otherwise the menu bar would recolor them.
    func updateIcon() {
        guard let button = item.button else { return }
        let up = allTunnels.filter(active.contains)
        button.imagePosition = .imageLeading
        button.imageHugsTitle = true                   // no gap between icon and labels
        button.toolTip = up.isEmpty ? "WireGuard: no tunnel"
            : "WireGuard: " + up.map { stale.contains($0) ? describeStale($0) : $0 }.joined(separator: ", ")

        let symbol = up.isEmpty ? "lock.shield" : "lock.shield.fill"
        var img = NSImage(systemSymbolName: symbol, accessibilityDescription: "WireGuard")
        let upColors = up.map(color(of:))
        let shieldColor: NSColor? = !stale.isEmpty ? staleColor
            : (upColors.first.map { c in upColors.allSatisfy { $0 == c } ? c : nil } ?? nil)
        if let c = shieldColor {
            img = img?.withSymbolConfiguration(.init(paletteColors: [c]))
            img?.isTemplate = false
        } else {
            img?.isTemplate = true
        }
        button.image = img

        if up.isEmpty { button.title = ""; return }
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize - 1, weight: .semibold)
        let title = NSMutableAttributedString()
        for (i, t) in up.enumerated() {
            if i > 0 {
                // "+" between labels: shared color if all tunnels have one, neutral gray otherwise
                title.append(NSAttributedString(string: "+", attributes: [
                    .font: font, .foregroundColor: shieldColor ?? NSColor.systemGray]))
            }
            let text = (labels[t] ?? t) + (stale.contains(t) ? "!" : "")
            title.append(NSAttributedString(string: text, attributes: [.foregroundColor: color(of: t), .font: font]))
        }
        button.attributedTitle = title
    }

    // ---- Menu ----

    func disabledItem(_ title: String) -> NSMenuItem {
        let mi = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        mi.isEnabled = false
        return mi
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        groups = loadGroups()                          // pick up config edits
        setStatus(readStatus(groups))
        menu.removeAllItems()

        if groups.isEmpty { menu.addItem(disabledItem("No tunnel configured")) }
        for (i, g) in groups.enumerated() {
            let upCount = g.tunnels.filter(active.contains).count
            let mi = NSMenuItem(title: g.title, action: #selector(toggle(_:)), keyEquivalent: "")
            mi.target = self
            mi.tag = i
            mi.state = upCount == g.tunnels.count ? .on : (upCount > 0 ? .mixed : .off)
            menu.addItem(mi)
        }

        menu.addItem(.separator())
        menu.addItem(disabledItem("Connected:"))
        let up = allTunnels.filter(active.contains)
        if up.isEmpty { menu.addItem(disabledItem("  none")) }
        let details = up.isEmpty ? nil : readDetails()
        for t in up {
            // Colored dot (or warning sign) in the tunnel's menu bar color
            let mi = disabledItem("")
            let font = NSFont.menuFont(ofSize: 0)      // attributed titles default to a smaller font
            let line = NSMutableAttributedString(string: "  ", attributes: [.font: font])
            line.append(NSAttributedString(string: stale.contains(t) ? "⚠︎" : "●",
                                           attributes: [.foregroundColor: color(of: t), .font: font]))
            line.append(NSAttributedString(string: " " + (stale.contains(t) ? describeStale(t) : t),
                                           attributes: [.foregroundColor: NSColor.secondaryLabelColor, .font: font]))
            mi.attributedTitle = line
            menu.addItem(mi)
            for line in detailLines(t, details) { menu.addItem(disabledItem("      " + line)) }
        }
        if !up.isEmpty && !healthAvailable {
            menu.addItem(disabledItem("  (health check unavailable: sudoers rule missing)"))
        }
        let downAll = NSMenuItem(title: "Disconnect All", action: #selector(disconnectAll), keyEquivalent: "d")
        downAll.target = self
        downAll.isEnabled = !up.isEmpty
        menu.addItem(downAll)

        menu.addItem(.separator())
        let show = NSMenuItem(title: "Status (wg show)…", action: #selector(showStatus), keyEquivalent: "")
        show.target = self
        menu.addItem(show)
        let edit = NSMenuItem(title: "Edit Tunnel List…", action: #selector(editConfig), keyEquivalent: ",")
        edit.target = self
        menu.addItem(edit)
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    // Info lines under an active tunnel:
    //   IP 10.8.0.2 · utun4
    //   Endpoint 203.0.113.7:51820
    //   ↓ 12.3 MB  ↑ 1.2 MB · up 1h 5m
    func detailLines(_ t: String, _ details: [String: Details]?) -> [String] {
        var lines: [String] = []
        let ips = confValues(t, "Address").joined(separator: ", ")
        let iface = ifaces[t] ?? "?"
        lines.append(ips.isEmpty ? iface : "IP \(ips) · \(iface)")
        let d = details?[iface]
        if let d = d, !d.endpoints.isEmpty {
            lines.append("Endpoint " + d.endpoints.joined(separator: ", "))
        }
        var last: [String] = []
        if let d = d { last.append("↓ \(formatBytes(d.rx))  ↑ \(formatBytes(d.tx))") }
        if let since = upSince[t] {
            let dur = formatDuration(Date().timeIntervalSince(since))
            last.append(upBeforeLaunch.contains(t) ? "up > \(dur)" : "up \(dur)")
        }
        if !last.isEmpty { lines.append(last.joined(separator: " · ")) }
        return lines
    }

    // Runs a shell command as root (one Touch ID), then refreshes the status
    func runPrivileged(_ command: String) {
        let g = groups
        queue.async {
            let r = sudo(command)
            let status = self.readStatus(g)
            DispatchQueue.main.async {
                self.setStatus(status)
                if r.status != 0 && !r.output.contains("-128") {   // -128 = user cancelled
                    self.alert("WireGuard Error", r.output)
                }
            }
        }
    }

    // Brings a group up (only its missing tunnels) or, if fully up, brings it down.
    // Other groups are never touched, so several groups can be up at once.
    @objc func toggle(_ sender: NSMenuItem) {
        guard sender.tag < groups.count else { return }
        let g = groups[sender.tag]
        if g.tunnels.allSatisfy(active.contains) {
            let cmds = g.tunnels.reversed().map { "\(wgQuick) down \(wgQuickTarget($0))" }
            runPrivileged(cmds.joined(separator: " && "))
            return
        }
        let missing = g.tunnels.filter { !active.contains($0) }
        let issues = conflicts(bringingUp: missing, alreadyUp: allTunnels.filter(active.contains))
        if !issues.isEmpty && !confirm("Routing Conflict",
                                       issues.joined(separator: "\n") + "\n\nThe affected traffic may go through the wrong tunnel.",
                                       ok: "Connect Anyway") { return }
        runPrivileged(missing.map { "\(wgQuick) up \(wgQuickTarget($0))" }.joined(separator: " && "))
    }

    // Brings every active tunnel down, in reverse order, with a single Touch ID.
    // Keeps going if one fails.
    @objc func disconnectAll() {
        let up = allTunnels.filter(active.contains).reversed()
        guard !up.isEmpty else { return }
        let cmds = up.map { "\(wgQuick) down \(wgQuickTarget($0)) || rc=1" }
        runPrivileged("rc=0; " + cmds.joined(separator: "; ") + "; exit $rc")
    }

    @objc func showStatus() {
        queue.async {
            let r = sudo("\(wg) show")
            DispatchQueue.main.async {
                self.alert("wg show", r.output.isEmpty ? "(no active tunnel)" : r.output)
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

    func confirm(_ title: String, _ text: String, ok: String) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = title
        a.informativeText = text
        a.addButton(withTitle: ok)
        a.addButton(withTitle: "Cancel")
        return a.runModal() == .alertFirstButtonReturn
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
