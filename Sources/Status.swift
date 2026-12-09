import Foundation

// ---- Status detection (no root needed) -------------------------------------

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
let graceAfterWake: TimeInterval = 45                  // after sleep or a network change
