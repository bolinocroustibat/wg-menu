import Cocoa

// ---- Config file -------------------------------------------------------------
//
// ~/.config/wgmenu/config.json5, re-read every time the menu opens (no rebuild
// needed). JSON5: comments and trailing commas allowed, keys need no quotes.
//
//     {
//       tunnels: [
//         { name: "work", label: "WRK", color: "blue", checks: ["https://intranet.example/"] },
//         { name: "home" },
//       ],
//       groups: [["work", "work-git"]],
//     }
//
// tunnels: one menu entry per tunnel, in this order. Only `name` (the .conf
// file name without .conf) is required.
// groups: tunnels brought up together (in order) and down together (reverse
// order) with one click. A grouped tunnel appears only as its group, at the
// position of its first member in `tunnels`.
// .conf files found on disk but not listed get their own entry at the end.
//
// If the file does not exist, it is converted from the old line-based
// tunnels.conf (kept as tunnels.conf.bak), or generated from the .conf files.

let configDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/wgmenu")
let configURL = configDir.appendingPathComponent("config.json5")
let legacyConfigURL = configDir.appendingPathComponent("tunnels.conf")

struct TunnelEntry: Decodable {
    var name: String
    var label: String?
    var color: String?
    var checks: [String]?
}

struct ConfigFile: Decodable {
    var tunnels: [TunnelEntry]?
    var groups: [[String]]?
}

let knownKeys: [String: Set<String>] = [
    "top level": ["tunnels", "groups"],
    "tunnel": ["name", "label", "color", "checks"],
]

// Problems found in the config file, shown at the top of the menu
var configProblems: [String] = []
// Last valid menu entries, kept when the file has a syntax error
var lastGoodGroups: [Group] = []

// Only safe names: they end up in a root shell command
func isValidTunnelName(_ s: String) -> Bool {
    let valid = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_+.-"))
    return !s.isEmpty && s.unicodeScalars.allSatisfy(valid.contains)
}

// Reads the menu entries (and labels, colors, checks) from the config file
func loadGroups() -> [Group] {
    createConfigIfMissing()
    guard let data = try? Data(contentsOf: configURL) else {
        configProblems = ["can't read \(configURL.path)"]
        return lastGoodGroups
    }
    let decoder = JSONDecoder()
    decoder.allowsJSON5 = true
    let file: ConfigFile
    do { file = try decoder.decode(ConfigFile.self, from: data) } catch {
        configProblems = [describe(error), "using the last valid config"]
        return lastGoodGroups
    }
    var problems = unknownKeys(data)

    var custom: [String: String] = [:]
    var customColors: [String: NSColor] = [:]
    var customChecks: [String: [String]] = [:]
    var listed: [String] = []
    for t in file.tunnels ?? [] {
        guard isValidTunnelName(t.name) else { problems.append("invalid tunnel name \"\(t.name)\""); continue }
        guard !listed.contains(t.name) else { problems.append("\(t.name) is listed twice"); continue }
        listed.append(t.name)
        if let l = t.label, !l.isEmpty { custom[t.name] = l }
        if let c = t.color {
            if let parsed = parseColor(c) { customColors[t.name] = parsed }
            else { problems.append("\(t.name): unknown color \"\(c)\"") }
        }
        for target in t.checks ?? [] {
            if isValidCheckTarget(target) { customChecks[t.name, default: []].append(target) }
            else { problems.append("\(t.name): invalid check \"\(target)\"") }
        }
    }

    // Groups: a tunnel belongs to at most one, which replaces its own entry
    var groupOf: [String: Group] = [:]
    var fileGroups: [Group] = []
    for names in file.groups ?? [] {
        if let bad = names.first(where: { !isValidTunnelName($0) }) {
            problems.append("invalid tunnel name \"\(bad)\" in groups"); continue
        }
        if let dup = names.first(where: { groupOf[$0] != nil }) {
            problems.append("\(dup) is in several groups"); continue
        }
        guard !names.isEmpty else { continue }
        let g = Group(tunnels: names)
        fileGroups.append(g)
        for n in names { groupOf[n] = g }
    }

    // Menu entries: listed tunnels in order (a group where its first member is),
    // then groups none of whose members are listed, then unlisted .conf files
    var groups: [Group] = []
    var placed = Set<String>()
    func place(_ g: Group) {
        guard !placed.contains(g.title) else { return }
        placed.insert(g.title)
        groups.append(g)
    }
    for n in listed { place(groupOf[n] ?? Group(tunnels: [n])) }
    for g in fileGroups { place(g) }
    let known = Set(groups.flatMap { $0.tunnels })
    for n in availableTunnels() where !known.contains(n) { place(Group(tunnels: [n])) }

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
    configProblems = problems
    lastGoodGroups = groups
    return groups
}

// "tunnels[2].color: expected a string" / "Unexpected character … around line 4, column 12."
func describe(_ error: Error) -> String {
    func path(_ p: [CodingKey]) -> String {
        p.map { $0.intValue.map { "[\($0)]" } ?? ".\($0.stringValue)" }.joined()
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }
    switch error as? DecodingError {
    case .dataCorrupted(let ctx)?:
        let underlying = (ctx.underlyingError as NSError?)?.userInfo[NSDebugDescriptionErrorKey] as? String
        return underlying ?? ctx.debugDescription
    case .typeMismatch(let type, let ctx)?:
        return "\(path(ctx.codingPath)): expected \(type == String.self ? "a string" : "\(type)")"
    case .valueNotFound(_, let ctx)?:
        return "\(path(ctx.codingPath)): missing value"
    case .keyNotFound(let key, let ctx)?:
        let where_ = path(ctx.codingPath)
        return (where_.isEmpty ? "" : where_ + ": ") + "missing \"\(key.stringValue)\""
    default:
        return error.localizedDescription
    }
}

// Typos like "colour" would otherwise be silently ignored
func unknownKeys(_ data: Data) -> [String] {
    guard let root = try? JSONSerialization.jsonObject(with: data, options: .json5Allowed) as? [String: Any]
    else { return [] }
    var out: [String] = []
    func check(_ obj: [String: Any], _ kind: String, _ owner: String) {
        for k in obj.keys.sorted() where !knownKeys[kind]!.contains(k) {
            out.append("unknown key \"\(k)\"" + (owner.isEmpty ? "" : " in \(owner)"))
        }
    }
    check(root, "top level", "")
    for t in root["tunnels"] as? [[String: Any]] ?? [] {
        check(t, "tunnel", (t["name"] as? String).map { "tunnel \(quoted($0))" } ?? "a tunnel")
    }
    return out
}

// ---- Creating the file ----

func createConfigIfMissing() {
    let fm = FileManager.default
    guard !fm.fileExists(atPath: configURL.path) else { return }
    try? fm.createDirectory(at: configDir, withIntermediateDirectories: true)
    var tunnels = availableTunnels().map { TunnelEntry(name: $0) }
    var groups: [[String]] = []
    if let text = try? String(contentsOf: legacyConfigURL, encoding: .utf8) {
        (tunnels, groups) = parseLegacy(text)
    }
    guard (try? json5(tunnels, groups).write(to: configURL, atomically: true, encoding: .utf8)) != nil
    else { return }
    if fm.fileExists(atPath: legacyConfigURL.path) {
        let bak = legacyConfigURL.appendingPathExtension("bak")
        try? fm.removeItem(at: bak)
        try? fm.moveItem(at: legacyConfigURL, to: bak)
    }
}

// Old format: one menu entry per line, name[:label[:color]] tokens, several
// names on a line form a group, `check <tunnel> <target>` lines, # comments
func parseLegacy(_ text: String) -> (tunnels: [TunnelEntry], groups: [[String]]) {
    var tunnels: [TunnelEntry] = []
    var groups: [[String]] = []
    var index: [String: Int] = [:]
    var pendingChecks: [(String, String)] = []
    for line in text.split(separator: "\n") {
        let l = line.trimmingCharacters(in: .whitespaces)
        if l.isEmpty || l.hasPrefix("#") { continue }
        let tokens = l.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        if tokens.count == 3, tokens[0] == "check" { pendingChecks.append((tokens[1], tokens[2])); continue }
        var names: [String] = []
        for token in tokens {
            let parts = token.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            guard isValidTunnelName(parts[0]), index[parts[0]] == nil else { continue }
            var t = TunnelEntry(name: parts[0])
            if parts.count >= 2, !parts[1].isEmpty { t.label = parts[1] }
            if parts.count == 3, !parts[2].isEmpty { t.color = parts[2] }
            index[t.name] = tunnels.count
            tunnels.append(t)
            names.append(t.name)
        }
        if names.count > 1 { groups.append(names) }
    }
    for (name, target) in pendingChecks {
        if index[name] == nil { index[name] = tunnels.count; tunnels.append(TunnelEntry(name: name)) }
        tunnels[index[name]!].checks = (tunnels[index[name]!].checks ?? []) + [target]
    }
    return (tunnels, groups)
}

func quoted(_ s: String) -> String {
    "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
}

func json5(_ tunnels: [TunnelEntry], _ groups: [[String]]) -> String {
    var out = """
    // WGMenu configuration (JSON5: comments and trailing commas allowed).
    // Re-read every time the menu opens.
    //
    // tunnels: one menu entry per tunnel, in this order. Only "name" is required
    // (the .conf file name without .conf). Optional:
    //   label:  menu bar label (default: initials, work-git -> WG)
    //   color:  red, orange, yellow, green, mint, teal, cyan, blue, indigo, purple,
    //           pink, brown, gray, white or "#ff8800" (default red)
    //   checks: reachability checks while up, e.g. ["10.0.0.1", "git.internal:22",
    //           "https://intranet.example/"]
    // groups: tunnels brought up together with one click, e.g. [["work", "work-git"]].
    //         A grouped tunnel appears only as its group.
    // .conf files not listed here are added at the end of the menu.
    {
      tunnels: [

    """
    for t in tunnels {
        var fields = ["name: \(quoted(t.name))"]
        if let l = t.label { fields.append("label: \(quoted(l))") }
        if let c = t.color { fields.append("color: \(quoted(c))") }
        if let cs = t.checks { fields.append("checks: [" + cs.map(quoted).joined(separator: ", ") + "]") }
        out += "    { " + fields.joined(separator: ", ") + " },\n"
    }
    out += "  ],\n"
    if !groups.isEmpty {
        out += "  groups: [\n"
        for g in groups { out += "    [" + g.map(quoted).joined(separator: ", ") + "],\n" }
        out += "  ],\n"
    }
    return out + "}\n"
}
