import Cocoa
import Network
import UserNotifications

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

    // Reachability checks (`checks` in the config file)
    var probeResults: [String: [String: ProbeResult]] = [:]   // tunnel -> target -> last result
    var probeFailures: [String: Int] = [:]             // consecutive failed rounds
    var unreachable = Set<String>()                    // a check failed failuresBeforeAlert times
    var probing = false
    var lastProbe = Date.distantPast
    let probeQueue = DispatchQueue(label: "wgmenu.probes")

    // After a wake or a network change, sessions need a fresh handshake: during this
    // window tunnels can recover but are not newly reported as unresponsive.
    var quietUntil = Date.distantPast
    var networkSignature: String? = nil
    let pathMonitor = NWPathMonitor()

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
        Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            self?.refresh()
            self?.probeIfDue()
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.networkMayHaveChanged()
        }
        // Physical network changes (Wi-Fi switch, Ethernet plugged…). utun interfaces
        // are ignored, otherwise every tunnel going up or down would count.
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let names = path.availableInterfaces.filter { $0.type != .other }.map(\.name).sorted()
            let sig = "\(path.status) " + names.joined(separator: ",")
            DispatchQueue.main.async {
                guard let self = self else { return }
                let changed = self.networkSignature != nil && self.networkSignature != sig
                self.networkSignature = sig
                if changed { self.networkMayHaveChanged() }
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "wgmenu.path"))
    }

    // Wake from sleep or network change: check right away instead of waiting for the
    // next tick. Probes also send traffic, which triggers a new handshake.
    func networkMayHaveChanged() {
        quietUntil = Date().addingTimeInterval(graceAfterWake)
        refresh()
        runProbes()
    }

    // True while a tunnel is too fresh (just up, just woken) to be declared unhealthy
    func inGrace(_ t: String, _ now: Date = Date()) -> Bool {
        now < quietUntil || now.timeIntervalSince(upSince[t] ?? now) <= graceAfterUp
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
                   !inGrace(t, now) || stale.contains(t) { newStale.insert(t) }
            }
        }
        let wentStale = allTunnels.filter { newStale.contains($0) && !stale.contains($0) }
        let recovered = allTunnels.filter { stale.contains($0) && !newStale.contains($0) && names.contains($0) }

        let notify = statusKnown
        active = names
        stale = newStale
        statusKnown = true
        // Checks of tunnels that went down are forgotten; new ones are checked soon
        for t in wentDown { probeResults[t] = nil; probeFailures[t] = nil; unreachable.remove(t) }
        if wentUp.contains(where: { checks[$0] != nil }) { lastProbe = .distantPast }
        updateIcon()
        guard notify else { return }

        var lines: [String] = []
        if !wentUp.isEmpty { lines.append("Connected: " + wentUp.joined(separator: ", ")) }
        if !wentDown.isEmpty { lines.append("Disconnected: " + wentDown.joined(separator: ", ")) }
        if !wentStale.isEmpty { lines.append("Not responding: " + wentStale.map(describeStale).joined(separator: ", ")) }
        if !recovered.isEmpty { lines.append("Responding again: " + recovered.joined(separator: ", ")) }
        post(lines)
    }

    // One notification listing what changed, and what is still up as subtitle
    func post(_ lines: [String]) {
        guard !lines.isEmpty else { return }
        let up = allTunnels.filter(active.contains)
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

    // "work (10.0.0.1: no reply)"
    func describeUnreachable(_ t: String) -> String {
        let failed = (checks[t] ?? []).filter { probeResults[t]?[$0]?.ok == false }
            .map { "\($0): \(probeResults[t]![$0]!.detail)" }
        return failed.isEmpty ? t : "\(t) (\(failed.joined(separator: ", ")))"
    }

    func describeProblem(_ t: String) -> String {
        stale.contains(t) ? describeStale(t) : unreachable.contains(t) ? describeUnreachable(t) : t
    }

    var unhealthy: Set<String> { stale.union(unreachable) }

    // ---- Reachability checks ----

    func probeIfDue() {
        let anyFailing = probeFailures.values.contains { $0 > 0 }
        if Date().timeIntervalSince(lastProbe) >= (anyFailing ? recheckInterval : checkInterval) { runProbes() }
    }

    // Runs every check of the active tunnels in parallel, then updates the state
    func runProbes() {
        let jobs = allTunnels.filter(active.contains).flatMap { t in (checks[t] ?? []).map { (t, $0) } }
        guard !probing, !jobs.isEmpty else { return }
        probing = true
        lastProbe = Date()
        probeQueue.async {
            var results = [ProbeResult?](repeating: nil, count: jobs.count)
            let lock = NSLock()
            DispatchQueue.concurrentPerform(iterations: jobs.count) { i in
                let r = probe(jobs[i].1)
                lock.lock(); results[i] = r; lock.unlock()
            }
            DispatchQueue.main.async {
                var byTunnel: [String: [String: ProbeResult]] = [:]
                for (i, job) in jobs.enumerated() { byTunnel[job.0, default: [:]][job.1] = results[i] }
                self.probing = false
                self.lastProbe = Date()
                self.setProbeResults(byTunnel)
            }
        }
    }

    // A tunnel becomes unreachable after failuresBeforeAlert failed rounds outside its
    // grace period, and reachable again as soon as every check passes
    func setProbeResults(_ byTunnel: [String: [String: ProbeResult]]) {
        var newlyDown: [String] = [], back: [String] = []
        for (t, results) in byTunnel where active.contains(t) {
            probeResults[t] = results
            if results.values.allSatisfy(\.ok) {
                probeFailures[t] = 0
                if unreachable.remove(t) != nil { back.append(t) }
            } else if !inGrace(t) {
                probeFailures[t, default: 0] += 1
                if probeFailures[t]! >= failuresBeforeAlert, unreachable.insert(t).inserted { newlyDown.append(t) }
            }
        }
        updateIcon()
        var lines: [String] = []
        if !newlyDown.isEmpty { lines.append("Not reachable: " + newlyDown.map(describeUnreachable).joined(separator: ", ")) }
        if !back.isEmpty { lines.append("Reachable again: " + back.joined(separator: ", ")) }
        post(lines)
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
    func color(of t: String) -> NSColor { unhealthy.contains(t) ? staleColor : (colors[t] ?? defaultColor) }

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
            : "WireGuard: " + up.map(describeProblem).joined(separator: ", ")

        let symbol = up.isEmpty ? "lock.shield" : "lock.shield.fill"
        var img = NSImage(systemSymbolName: symbol, accessibilityDescription: "WireGuard")
        let upColors = up.map(color(of:))
        let shieldColor: NSColor? = up.contains(where: unhealthy.contains) ? staleColor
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
            let text = (labels[t] ?? t) + (unhealthy.contains(t) ? "!" : "")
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

        for p in configProblems {
            let mi = NSMenuItem(title: "⚠︎ Config: \(p)", action: #selector(editConfig), keyEquivalent: "")
            mi.target = self
            menu.addItem(mi)
        }
        if !configProblems.isEmpty { menu.addItem(.separator()) }
        if groups.isEmpty { menu.addItem(disabledItem("No tunnel configured")) }
        let unreadable = unreadableConfs(allTunnels)
        for (i, g) in groups.enumerated() {
            let upCount = g.tunnels.filter(active.contains).count
            let mi = NSMenuItem(title: g.title, action: #selector(toggle(_:)), keyEquivalent: "")
            mi.target = self
            mi.tag = i
            mi.state = upCount == g.tunnels.count ? .on : (upCount > 0 ? .mixed : .off)
            menu.addItem(mi)
            for t in g.tunnels where unreadable[t] != nil {
                menu.addItem(disabledItem("    ⚠︎ \(t).conf not readable, status unknown (click to fix)"))
            }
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
            line.append(NSAttributedString(string: unhealthy.contains(t) ? "⚠︎" : "●",
                                           attributes: [.foregroundColor: color(of: t), .font: font]))
            line.append(NSAttributedString(string: " " + describeProblem(t),
                                           attributes: [.foregroundColor: NSColor.secondaryLabelColor, .font: font]))
            mi.attributedTitle = line
            menu.addItem(mi)
            for line in detailLines(t, details) { menu.addItem(disabledItem("      " + line)) }
        }
        if !up.isEmpty && !healthAvailable {
            menu.addItem(disabledItem("  (health check unavailable: sudoers rule missing)"))
        }
        let unhealthyUp = up.filter(unhealthy.contains)
        if !unhealthyUp.isEmpty {
            let re = NSMenuItem(title: "Reconnect Unresponsive (\(unhealthyUp.joined(separator: ", ")))",
                                action: #selector(reconnectUnhealthy), keyEquivalent: "r")
            re.target = self
            menu.addItem(re)
        }
        let downAll = NSMenuItem(title: "Disconnect All", action: #selector(disconnectAll), keyEquivalent: "d")
        downAll.target = self
        downAll.isEnabled = !up.isEmpty
        menu.addItem(downAll)

        menu.addItem(.separator())
        let show = NSMenuItem(title: "Status (wg show)…", action: #selector(showStatus), keyEquivalent: "")
        show.target = self
        menu.addItem(show)
        let edit = NSMenuItem(title: "Edit Config…", action: #selector(editConfig), keyEquivalent: ",")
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
        for target in checks[t] ?? [] { lines.append(describeProbe(target, probeResults[t]?[target])) }
        return lines
    }

    // Runs a shell command as root (one Touch ID), then refreshes the status
    // `onSuccess` runs on the main thread before the new status is applied
    func runPrivileged(_ command: String, onSuccess: (() -> Void)? = nil) {
        let g = groups
        queue.async {
            let r = sudo(command)
            let status = self.readStatus(g)
            DispatchQueue.main.async {
                if r.status == 0 { onSuccess?() }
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
        // Unreadable config: status is unknown, so offer to fix ownership instead
        // of running wg-quick (it would fail with "already exists" if the tunnel is up)
        let unreadable = unreadableConfs(g.tunnels).values.sorted()
        if !unreadable.isEmpty {
            let files = unreadable.map { "'\($0)'" }.joined(separator: " ")
            if confirm("Tunnel Config Not Readable",
                       "WGMenu runs as your user and can't read:\n\(unreadable.joined(separator: "\n"))\n\n"
                       + "It can't tell whether the tunnel is up. Make the file yours? "
                       + "It stays private (mode 600).",
                       ok: "Fix") {
                runPrivileged("chown '\(NSUserName())' \(files) && chmod go-rwx \(files)")
            }
            return
        }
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

    // Brings unresponsive tunnels down and up again, with a single Touch ID.
    // They get a fresh grace period, since the status check may not see them go down.
    @objc func reconnectUnhealthy() {
        let ts = allTunnels.filter { active.contains($0) && unhealthy.contains($0) }
        guard !ts.isEmpty else { return }
        let cmds = ts.map { "{ \(wgQuick) down \(wgQuickTarget($0)); \(wgQuick) up \(wgQuickTarget($0)); } || rc=1" }
        runPrivileged("rc=0; " + cmds.joined(separator: "; ") + "; exit $rc") {
            let now = Date()
            for t in ts {
                self.upSince[t] = now
                self.upBeforeLaunch.remove(t)
                self.probeFailures[t] = 0
                self.unreachable.remove(t)
                self.stale.remove(t)
            }
            self.lastProbe = .distantPast
        }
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
