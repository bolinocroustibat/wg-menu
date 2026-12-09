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
    let queue = DispatchQueue(label: "wgmenu.queue")   // serializes privileged commands
    let statusQueue = DispatchQueue(label: "wgmenu.status")   // status reads, never blocked by them
    var operations: [String] = []                      // privileged commands: first running, others waiting

    // After a wake or a network change, sessions need a fresh handshake: during this
    // window tunnels can recover but are not newly reported as unresponsive.
    var quietUntil = Date.distantPast
    var networkSignature: String? = nil
    let pathMonitor = NWPathMonitor()

    // Auto-connect: rules are applied once per network change, so a tunnel toggled
    // by hand stays that way until the next change
    let location = LocationPermission()
    var network: CurrentNetwork? = nil                 // last stable network
    var pendingNetwork: CurrentNetwork? = nil          // seen once, waiting for confirmation
    var lastRuleNetwork: String? = nil                 // network rules were last applied for
    let autoConnectID = "wgmenu-autoconnect"

    func applicationDidFinishLaunching(_ n: Notification) {
        NSApp.setActivationPolicy(.accessory)          // no Dock icon
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert]) { _, _ in }
        center.setNotificationCategories([UNNotificationCategory(
            identifier: autoConnectID,
            actions: [UNNotificationAction(identifier: "connect", title: "Connect", options: [])],
            intentIdentifiers: [])])
        groups = loadGroups()
        if !autoRules.isEmpty { location.requestIfNeeded() }
        location.onChange = { [weak self] in self?.checkNetwork() }
        refresh()
        checkNetwork()
        Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            self?.refresh()
            self?.checkNetwork()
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
    // next tick
    func networkMayHaveChanged() {
        quietUntil = Date().addingTimeInterval(graceAfterWake)
        refresh()
        checkNetwork()
    }

    // ---- Auto-connect ----

    // A network must be seen twice, 3 s apart, to count (switching networks goes
    // through short intermediate states). Offline and unknown Wi-Fi names never
    // trigger rules, so a short drop and back to the same network changes nothing.
    func checkNetwork() {
        let n = currentNetwork()
        if n != pendingNetwork {
            pendingNetwork = n
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.checkNetwork() }
            return
        }
        let previous = network
        network = n
        if let p = previous, p != n, n.ruleName != nil { networkMayHaveChanged() }
        guard let name = n.ruleName, name != lastRuleNetwork else { return }
        lastRuleNetwork = name
        applyAutoRules(on: name)
    }

    // Tunnels to disconnect go down right away (one Touch ID); tunnels to connect
    // are offered in a notification, and Touch ID is asked only if it is clicked
    func applyAutoRules(on name: String) {
        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: [autoConnectID])
        let unreadable = unreadableConfs(allTunnels)
        let ruled = allTunnels.filter { autoRules[$0] != nil && unreadable[$0] == nil }
        let toDown = ruled.filter { active.contains($0) && !autoRules[$0]!.wantsUp(on: name) }
        let toUp = ruled.filter { !active.contains($0) && autoRules[$0]!.wantsUp(on: name) }
        let place = network?.description ?? name

        if !toDown.isEmpty {
            notify("\(place): disconnecting " + toDown.joined(separator: ", "))
            let cmds = toDown.reversed().map { "wgq down \(wgQuickTarget($0)) || rc=1" }
            runPrivileged("rc=0; " + cmds.joined(separator: "; ") + "; exit $rc",
                          label: "Disconnecting " + toDown.joined(separator: ", "))
        }
        if !toUp.isEmpty {
            notify("\(place): connect " + toUp.joined(separator: ", ") + "?",
                   id: autoConnectID, userInfo: ["tunnels": toUp])
        }
    }

    // Click on the auto-connect notification or its Connect button. The network may
    // have changed meanwhile: only tunnels the current network still wants are connected.
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        let content = response.notification.request.content
        let tunnels = content.userInfo["tunnels"] as? [String] ?? []
        let clicked = [UNNotificationDefaultActionIdentifier, "connect"].contains(response.actionIdentifier)
        DispatchQueue.main.async {
            defer { done() }
            guard content.categoryIdentifier == self.autoConnectID, clicked,
                  let name = self.network?.ruleName else { return }
            let still = tunnels.filter { !self.active.contains($0) && autoRules[$0]?.wantsUp(on: name) == true }
            if !still.isEmpty { self.bringUp(still) }
        }
    }

    func notify(_ body: String, id: String = UUID().uuidString, userInfo: [String: Any] = [:]) {
        let content = UNMutableNotificationContent()
        content.title = "WireGuard"
        content.body = body
        content.threadIdentifier = "wgmenu"
        content.userInfo = userInfo
        if id == autoConnectID { content.categoryIdentifier = autoConnectID }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }

    @objc func openLocationSettings() {
        location.requestIfNeeded()
        _ = run("/usr/bin/open", ["x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices"])
    }

    // True while a tunnel is too fresh (just up, just woken) to be declared stale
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

    // Show banners even though the app counts as "frontmost" while its menu is open
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .list])
    }

    func refresh() {
        let g = groups
        statusQueue.async {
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
        let shieldColor: NSColor? = up.contains(where: stale.contains) ? staleColor
            : (upColors.first.map { c in upColors.allSatisfy { $0 == c } ? c : nil } ?? nil)
        if let c = shieldColor {
            img = img?.withSymbolConfiguration(.init(paletteColors: [c]))
            img?.isTemplate = false
        } else {
            img?.isTemplate = true
        }
        button.image = img

        if !operations.isEmpty { button.toolTip! += "\n" + operations[0] + "…" }
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize - 1, weight: .semibold)
        let title = NSMutableAttributedString()
        defer {
            // "…" while a command runs or waits
            if !operations.isEmpty {
                title.append(NSAttributedString(string: "…", attributes: [.font: font, .foregroundColor: NSColor.systemGray]))
            }
            button.attributedTitle = title
        }
        for (i, t) in up.enumerated() {
            if i > 0 {
                // "+" between labels: shared color if all tunnels have one, neutral gray otherwise
                title.append(NSAttributedString(string: "+", attributes: [
                    .font: font, .foregroundColor: shieldColor ?? NSColor.systemGray]))
            }
            let text = (labels[t] ?? t) + (stale.contains(t) ? "!" : "")
            title.append(NSAttributedString(string: text, attributes: [.foregroundColor: color(of: t), .font: font]))
        }
    }

    // ---- Menu ----

    func disabledItem(_ title: String) -> NSMenuItem {
        let mi = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        mi.isEnabled = false
        return mi
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        groups = loadGroups()                          // pick up config edits
        if !autoRules.isEmpty { location.requestIfNeeded() }
        setStatus(readStatus(groups))
        menu.removeAllItems()

        for p in configProblems {
            let mi = NSMenuItem(title: "⚠︎ Config: \(p)", action: #selector(editConfig), keyEquivalent: "")
            mi.target = self
            menu.addItem(mi)
        }
        if !configProblems.isEmpty { menu.addItem(.separator()) }
        for (i, op) in operations.enumerated() {
            menu.addItem(disabledItem(i == 0 ? "⏳ \(op)…" : "      then: \(op)"))
        }
        if !operations.isEmpty { menu.addItem(.separator()) }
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
        if !autoRules.isEmpty {
            if network == .wifiUnknownName {
                let mi = NSMenuItem(title: "⚠︎ Auto-connect: Wi-Fi name unknown, allow Location for WGMenu…",
                                    action: #selector(openLocationSettings), keyEquivalent: "")
                mi.target = self
                menu.addItem(mi)
            } else {
                menu.addItem(disabledItem("Network: " + (network?.description ?? "…")))
            }
        }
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
        let staleUp = up.filter(stale.contains)
        if !staleUp.isEmpty {
            let re = NSMenuItem(title: "Reconnect Unresponsive (\(staleUp.joined(separator: ", ")))",
                                action: #selector(reconnectStale), keyEquivalent: "r")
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
        return lines
    }

    // Runs a shell command as root (one Touch ID) on the serial queue. `label`
    // ("Connecting work") is shown in the menu while it runs or waits for the
    // previous one. `done` gets the result on the main thread.
    func privileged(_ command: String, label: String, done: @escaping ((status: Int32, output: String)) -> Void) {
        operations.append(label)
        updateIcon()
        queue.async {
            let r = sudo(command)
            DispatchQueue.main.async {
                if let i = self.operations.firstIndex(of: label) { self.operations.remove(at: i) }
                done(r)
                self.updateIcon()
            }
        }
    }

    // Runs a shell command as root, then refreshes the status
    // `onSuccess` runs on the main thread before the new status is applied
    func runPrivileged(_ command: String, label: String, onSuccess: (() -> Void)? = nil) {
        let g = groups
        privileged(command, label: label) { r in
            if r.status == 0 { onSuccess?() }
            self.statusQueue.async {
                let status = self.readStatus(g)
                DispatchQueue.main.async {
                    self.setStatus(status)
                    if r.status != 0 && !r.output.contains("-128") {   // -128 = user cancelled
                        self.alert("WireGuard Error", r.output)
                    }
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
                runPrivileged("chown '\(NSUserName())' \(files) && chmod go-rwx \(files)",
                              label: "Fixing permissions of " + g.title)
            }
            return
        }
        if g.tunnels.allSatisfy(active.contains) {
            let cmds = g.tunnels.reversed().map { "wgq down \(wgQuickTarget($0))" }
            runPrivileged(cmds.joined(separator: " && "), label: "Disconnecting " + g.title)
            return
        }
        bringUp(g.tunnels.filter { !active.contains($0) })
    }

    // Brings tunnels up (one Touch ID), after a warning if their routes conflict
    // with the active ones
    func bringUp(_ missing: [String]) {
        let issues = conflicts(bringingUp: missing, alreadyUp: allTunnels.filter(active.contains))
        if !issues.isEmpty && !confirm("Routing Conflict",
                                       issues.joined(separator: "\n") + "\n\nThe affected traffic may go through the wrong tunnel.",
                                       ok: "Connect Anyway") { return }
        runPrivileged(missing.map { "wgq up \(wgQuickTarget($0))" }.joined(separator: " && "),
                      label: "Connecting " + missing.joined(separator: ", "))
    }

    // Brings every active tunnel down, in reverse order, with a single Touch ID.
    // Keeps going if one fails.
    @objc func disconnectAll() {
        let up = allTunnels.filter(active.contains).reversed()
        guard !up.isEmpty else { return }
        let cmds = up.map { "wgq down \(wgQuickTarget($0)) || rc=1" }
        runPrivileged("rc=0; " + cmds.joined(separator: "; ") + "; exit $rc", label: "Disconnecting all")
    }

    // Brings unresponsive tunnels down and up again, with a single Touch ID.
    // They get a fresh grace period, since the status check may not see them go down.
    @objc func reconnectStale() {
        let ts = allTunnels.filter { active.contains($0) && stale.contains($0) }
        guard !ts.isEmpty else { return }
        let cmds = ts.map { "{ wgq down \(wgQuickTarget($0)); wgq up \(wgQuickTarget($0)); } || rc=1" }
        runPrivileged("rc=0; " + cmds.joined(separator: "; ") + "; exit $rc",
                      label: "Reconnecting " + ts.joined(separator: ", ")) {
            let now = Date()
            for t in ts {
                self.upSince[t] = now
                self.upBeforeLaunch.remove(t)
                self.stale.remove(t)
            }
        }
    }

    @objc func showStatus() {
        privileged("'\(wg)' show", label: "Reading status") { r in
            self.alert("wg show", r.output.isEmpty ? "(no active tunnel)" : r.output)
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
