import Foundation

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
