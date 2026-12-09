// WGMenu: a tiny menu bar app to bring WireGuard tunnels up and down with
// wg-quick. Every menu entry is independent, so any number of tunnels can be
// up at the same time.
//
// Sources:
//   ConfigFile.swift config file (config.json5): parsing, migration
//   Config.swift     .conf lookup, labels, colors
//   Shell.swift      process and sudo helpers
//   Status.swift     active tunnels, handshakes, endpoints and traffic
//   Conflicts.swift  AllowedIPs overlap detection
//   Probes.swift     reachability checks (ping, TCP, HTTP)
//   AppDelegate.swift  menu bar item, menu, notifications, actions

import Cocoa

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
