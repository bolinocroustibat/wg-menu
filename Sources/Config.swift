import Cocoa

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
// A line `check <tunnel> <target>` is not a menu entry: it declares a
// reachability check run while that tunnel is up (see Probes.swift).
//
// If the file does not exist, it is created with one entry per *.conf file
// found in the WireGuard config directories (see confDirs).

struct Group {
    let tunnels: [String]   // bring-up order; bring-down uses the reverse order
    var title: String { tunnels.joined(separator: " + ") }
}

let configURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".config/wgmenu/tunnels.conf")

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

// Tunnel name -> path of its .conf when the file exists but this user can't read
// it (typically created with sudo, owned by root, mode 600). The app can't get
// its addresses, so the tunnel always looks down and "up" fails with
// "already exists".
func unreadableConfs(_ tunnels: [String]) -> [String: String] {
    let paths = tunnelPaths()
    var out: [String: String] = [:]
    for t in tunnels {
        if let p = paths[t], !FileManager.default.isReadableFile(atPath: p) { out[t] = p }
    }
    return out
}

// What wg-quick gets: the full .conf path when known (works whatever the directory
// and whichever wg-quick is installed), otherwise the bare name (wg-quick searches).
func wgQuickTarget(_ tunnel: String) -> String {
    tunnelPaths()[tunnel].map { "'\($0)'" } ?? tunnel
}

// Menu bar label of each tunnel, filled by loadGroups()
var labels: [String: String] = [:]

// Menu bar color of each tunnel, filled by loadGroups()
var colors: [String: NSColor] = [:]
// Reachability check targets of each tunnel, filled by loadGroups()
var checks: [String: [String]] = [:]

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
        # Reachability check while a tunnel is up: check <tunnel> <ip|host|host:port|url>,
        # e.g. check work 10.0.0.1 / check work https://intranet.example/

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
    var customChecks: [String: [String]] = [:]
    var groups: [Group] = text.split(separator: "\n").compactMap { line in
        let l = line.trimmingCharacters(in: .whitespaces)
        if l.isEmpty || l.hasPrefix("#") { return nil }
        // "check <tunnel> <target>": reachability check, not a menu entry
        let tokens = l.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        if tokens.count == 3, tokens[0] == "check" {
            if isValidCheckTarget(tokens[2]) { customChecks[tokens[1], default: []].append(tokens[2]) }
            return nil
        }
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
    checks = customChecks
    return groups
}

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
