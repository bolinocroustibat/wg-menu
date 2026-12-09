import Cocoa

// ---- Tunnel configs, labels and colors ---------------------------------------
//
// The menu config file is handled in ConfigFile.swift.

struct Group {
    let tunnels: [String]   // bring-up order; bring-down uses the reverse order
    var title: String { tunnels.joined(separator: " + ") }
}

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
