import Foundation

// ---- Reachability checks (no root needed) -----------------------------------
//
// Declared in tunnels.conf with `check <tunnel> <target>` lines. A target is:
//   10.0.0.1, fd00::1, git.internal   ping (ping6 for IPv6 literals)
//   10.0.0.5:22, [fd00::5]:22          TCP connection
//   https://intranet.example/health    HTTP(S) request: any HTTP response counts,
//                                      self-signed certificates are accepted
// Several checks per tunnel are allowed; the tunnel is reported as not reachable
// when any of them fails twice in a row.

struct ProbeResult {
    let ok: Bool
    let detail: String          // "HTTP 200", "no reply", "connection failed"…
    let elapsed: TimeInterval
}

let checkInterval: TimeInterval = 30                   // between rounds when all is fine
let recheckInterval: TimeInterval = 5                  // after a failure
let failuresBeforeAlert = 2                            // consecutive failed rounds

// Targets end up as process arguments (no shell), but must not look like options
func isValidCheckTarget(_ s: String) -> Bool {
    !s.isEmpty && !s.hasPrefix("-") && !s.contains(where: { $0.isWhitespace })
}

func probe(_ target: String) -> ProbeResult {
    let start = Date()
    func done(_ ok: Bool, _ detail: String) -> ProbeResult {
        ProbeResult(ok: ok, detail: detail, elapsed: Date().timeIntervalSince(start))
    }
    let lower = target.lowercased()

    // HTTP(S): curl prints the status code; exit 0 means a response was received
    if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
        let r = run("/usr/bin/curl", ["-sk", "-o", "/dev/null", "--max-time", "5",
                                      "-w", "%{http_code}", "--", target], timeout: 7)
        let code = r.output.trimmingCharacters(in: .whitespacesAndNewlines)
        if r.status == 0, code != "000" { return done(true, "HTTP \(code)") }
        return done(false, curlError(r.status))
    }

    // host:port or [v6]:port -> TCP connection
    if let (host, port) = splitHostPort(target) {
        let r = run("/usr/bin/nc", ["-z", "-G", "3", "-w", "3", host, port], timeout: 5)
        return done(r.status == 0, r.status == 0 ? "TCP open" : "connection failed")
    }

    // IP or host name -> ping (stops at the first reply)
    var v6 = in6_addr()
    let r = inet_pton(AF_INET6, target, &v6) == 1
        ? run("/sbin/ping6", ["-c", "3", "-o", "-i", "1", target], timeout: 4)
        : run("/sbin/ping", ["-c", "3", "-o", "-t", "4", target], timeout: 5)
    if r.status == 0 { return done(true, "ping") }
    return done(false, r.output.contains("Unknown host") || r.output.contains("cannot resolve")
                ? "unknown host" : "no reply")
}

// "10.0.0.5:22" -> ("10.0.0.5", "22"), "[fd00::5]:22" -> ("fd00::5", "22");
// nil for anything else (bare IPv6 addresses included)
func splitHostPort(_ s: String) -> (String, String)? {
    if s.hasPrefix("["), let close = s.firstIndex(of: "]") {
        let rest = s[s.index(after: close)...]
        guard rest.hasPrefix(":"), let port = Int(rest.dropFirst()), port > 0 else { return nil }
        return (String(s[s.index(after: s.startIndex)..<close]), String(port))
    }
    let parts = s.split(separator: ":", omittingEmptySubsequences: false)
    guard parts.count == 2, !parts[0].isEmpty, let port = Int(parts[1]), port > 0 else { return nil }
    return (String(parts[0]), String(port))
}

func curlError(_ status: Int32) -> String {
    switch status {
    case 6: return "unknown host"
    case 7: return "connection refused"
    case 28: return "timeout"
    case 35: return "TLS error"
    default: return "curl error \(status)"
    }
}

// "✓ https://git.internal  HTTP 200, 45 ms" / "✗ 10.0.0.1  no reply"
func describeProbe(_ target: String, _ r: ProbeResult?) -> String {
    guard let r = r else { return "… \(target)  checking" }
    let ms = Int(r.elapsed * 1000)
    return r.ok ? "✓ \(target)  \(r.detail), \(ms) ms" : "✗ \(target)  \(r.detail)"
}
