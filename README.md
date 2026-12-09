# WGMenu

A tiny macOS menu bar app to bring WireGuard tunnels up and down with `wg-quick`.

Unlike the official WireGuard app, **several tunnels can be up at the same time**: every menu entry is independent and never touches the others.

- Touch ID authentication (a plain `sudo -v` through `pam_tid`, which skips Touch ID under `sudo -A`), with a password dialog as fallback.
- One authentication per menu entry, even when it brings up several tunnels.
- Colored icon when connected, with a short label per active tunnel (custom color per tunnel); standard menu bar color when not.
- Status detection needs no root access and no sudoers rule.
- macOS notification when a tunnel connects, disconnects, stops answering or recovers.
- Optional auto-connect per tunnel depending on the Wi-Fi network (or Ethernet): disconnects right away, offers to connect in a notification.
- Immediate re-check after waking from sleep or switching networks, without false "not responding" alerts, and **Reconnect Unresponsive** (⌘R) to bring stuck tunnels down and up with one Touch ID.
- Warning before bringing up a tunnel whose routes conflict with an active one.
- **Disconnect All** (⌘D) brings everything down with a single Touch ID.
- Under each active tunnel: IP, interface, endpoint, traffic received/sent and uptime.
- Plain Swift sources built with `swiftc`, no Xcode project.

## Requirements

- macOS 13+ with the Xcode command line tools: `xcode-select --install`
- `wireguard-tools` (`wg`, `wg-quick`) and `bash` 4+, installed with Homebrew or zerobrew
- Tunnel configs (`<name>.conf`) in any of these directories, searched in this order (the first match wins when a name exists twice): `/etc/wireguard`, `/usr/local/etc/wireguard`, `/opt/homebrew/etc/wireguard`, `/opt/zerobrew/etc/wireguard`

### Recommended config location

`/etc/wireguard` is searched first by every `wg-quick` (Homebrew, zerobrew…), so configs there don't depend on a package manager. Keep the directory readable and the files private, so the app (which runs as your user) can read them while your private keys stay protected:

```sh
sudo mkdir -p /etc/wireguard && sudo chmod 755 /etc/wireguard
sudo mv /opt/homebrew/etc/wireguard/*.conf /etc/wireguard/   # or wherever they are now
chmod 600 /etc/wireguard/*.conf                                 # owned by you, private
```

A root-only `/etc/wireguard` (`700`) also works for bringing tunnels up and down, but the app then can't list or read the configs (see Troubleshooting).

### Touch ID for sudo

Enable it once (the file survives macOS updates):

```sh
sudo cp /etc/pam.d/sudo_local.template /etc/pam.d/sudo_local
sudo sed -i '' 's/^#auth/auth/' /etc/pam.d/sudo_local
```

Without it, the app asks for your password in a dialog instead.

### Tunnel health and details (optional)

To show tunnel details in the menu and detect tunnels that are up but no longer answering, the app runs three read-only commands with `sudo -n` (no prompt): `wg show all latest-handshakes` every 5 seconds, and `wg show all endpoints` / `wg show all transfer` when the menu opens. That needs a passwordless sudoers rule. It never runs `wg show all dump`, which would print private keys. Install the rule with:

```sh
WG=$(which wg)
echo "$USER ALL=(root) NOPASSWD: $WG show all latest-handshakes, $WG show all endpoints, $WG show all transfer" > /tmp/wgmenu.sudoers
sudo visudo -cf /tmp/wgmenu.sudoers && sudo install -m 440 -o root -g wheel /tmp/wgmenu.sudoers /etc/sudoers.d/wgmenu
```

Without it everything else works. The menu shows only IP, interface and uptime, and says the health check is unavailable.

## Build and run

```sh
./build.sh
open WGMenu.app
```

To install it permanently, move `WGMenu.app` to `/Applications` and add it in **System Settings > General > Login Items**.

After a code change: `pkill WGMenu; ./build.sh && open WGMenu.app`

## Source layout

| File | Contents |
|---|---|
| `Sources/main.swift` | Entry point |
| `Sources/ConfigFile.swift` | Config file (`config.jsonc`): parsing, migration from `tunnels.conf` |
| `Sources/Config.swift` | `.conf` lookup, labels, colors |
| `Sources/Shell.swift` | Process and `sudo` helpers |
| `Sources/Status.swift` | Active tunnels, handshakes, endpoints and traffic |
| `Sources/Conflicts.swift` | `AllowedIPs` overlap detection |
| `Sources/Network.swift` | Current network (Wi-Fi name, Ethernet), auto-connect rules, Location permission |
| `Sources/AppDelegate.swift` | Menu bar item, menu, notifications, actions |

## Configuration

Edit `~/.config/wgmenu/config.jsonc`, or use **Edit Config…** (⌘,) in the menu. The file is re-read every time the menu opens, so no rebuild or restart is needed.

It is JSON with comments (`//` and `/* */`); trailing commas are accepted too. On first launch it is generated with one entry per `.conf` file found (or converted from the old `tunnels.conf`, kept as `tunnels.conf.bak`):

```jsonc
{
  "tunnels": [
    { "name": "work", "label": "WRK", "color": "blue" },
    { "name": "work-git", "color": "purple" },
    { "name": "home", "label": "HOME", "color": "#2ecc71", "auto": { "except": ["MyBox"] } }
  ],
  "groups": [
    ["work", "work-git"]
  ]
}
```

- `tunnels`: one menu entry per tunnel, in this order. Each entry is a separate toggle, and any number of them can be up at the same time. Only `name` is required: the `.conf` file name without the extension, looked up in all the directories listed above.
- `groups` (optional): tunnels brought up together with a single click and a single Touch ID (in order), and down together (in reverse order). A grouped tunnel appears only as its group, at the position of its first member in `tunnels`.

Tunnels found on disk but not listed in the file are added at the end of the menu, so a new `.conf` shows up without editing anything. Delete the file to regenerate it.

Mistakes (syntax error, unknown key, unknown color…) are listed at the top of the menu; clicking one opens the file. On a syntax error the app keeps using the last valid config.

### Menu bar labels and colors

When tunnels are up, the shield is filled and a short label is shown for each one. By default the label is the initials of the dash-separated parts of the name (`work` → `W`, `work-git` → `WG`, `home` → `H`); if two tunnels would get the same initials, their full names are used. Set `label` to choose another one.

`color` (red by default): `red`, `orange`, `yellow`, `green`, `mint`, `teal`, `cyan`, `blue`, `indigo`, `purple`, `pink`, `brown`, `gray`, `white`, or a hex value (`#ff8800`).

- Each label is drawn in its tunnel's color, and so is its dot in the menu.
- With several tunnels up, labels are joined with `+` (e.g. `W+WG+H`).
- The shield takes the color of the active tunnels when they all share one; with different colors it stays the standard menu bar color.
- A tunnel that stopped answering turns orange and its label gets a `!` (e.g. `WRK!`), so it remains visible even if its own color is orange.

The full names are in the tooltip and in the menu.

### Auto-connect

A tunnel's `auto` rule says on which networks it should be up:

```jsonc
{ "name": "work", "auto": { "except": ["MyBox", "Office 5G", "ethernet"] } },  // up everywhere except these
{ "name": "lab",  "auto": { "only": ["Office 5G", "Office-Guests"] } }         // up only on these
```

Networks are Wi-Fi names (SSIDs, case-sensitive), or `ethernet` for any wired network. A tunnel can have `only` or `except`, not both.

- Rules are applied when the network changes (and at launch), not continuously: a tunnel toggled by hand stays that way until the next change. A short drop back to the same network changes nothing.
- Tunnels to **disconnect** go down right away, with a Touch ID, and a notification says why.
- Tunnels to **connect** are offered in a notification: clicking it (or its **Connect** button) asks for Touch ID and brings them up, with the usual routing conflict warning. Nothing happens if it is ignored.
- The network is the one carrying the default route. The current one is shown in the menu.

Reading the Wi-Fi name needs the **Location** permission (macOS asks when a rule is first configured). Without it the menu shows a warning and rules are not applied on Wi-Fi. The app is ad-hoc signed, so macOS may ask again after a rebuild.

## How it works

- **Toggle**: clicking an entry runs a single `sudo -A sh -c 'wg-quick up /path/a.conf && wg-quick up /path/b.conf'`. The full path is passed because `wg-quick` only searches its own prefix (zerobrew's ignores `/opt/homebrew`). If the entry is already fully up, it runs `down` in reverse order. If it is partially up, only the missing tunnels are brought up.
- **Status**: every 5 seconds, the app reads the `Address` of each tunnel's `.conf` and checks whether a `utunN` interface carries it (`ifconfig`). Two tunnels must therefore not share the same address.
- **Notifications**: when the status check sees a tunnel appear, disappear, stop answering or recover, a notification lists what changed and what is still up. macOS asks for permission on first launch; to get banners that go away by themselves rather than alerts that stay until clicked, pick **Banners** in System Settings > Notifications > WGMenu.
- **Details**: IP comes from the `.conf`, endpoint and traffic from `wg show`. Uptime is counted from when the app saw the tunnel come up; for tunnels already up when the app started it shows `up > …`.
- **Health**: a tunnel is shown in orange (label and shield) and reported as not answering when its latest handshake is older than 200 s, or when it has had no handshake 30 s after coming up. This relies on `PersistentKeepalive` (which renews the handshake about every 2 minutes); without it an idle tunnel would look dead.
- **Sleep and network changes**: on wake, or when the physical network changes (Wi-Fi switch, Ethernet plugged; tunnel interfaces are ignored), the status is checked immediately instead of at the next tick. For the next 45 s, tunnels can recover but aren't reported as unresponsive, since their old handshake is expected to be stale. **Reconnect Unresponsive** (⌘R, shown only when needed) runs `wg-quick down` then `up` for each orange tunnel with a single Touch ID.
- **Conflicts**: before bringing tunnels up, their `AllowedIPs` are compared with the active ones. A catch-all (`0.0.0.0/0`, `::/0`) next to specific ranges is a normal split tunnel and is accepted. Two catch-alls, or two overlapping specific ranges, trigger a warning with "Connect Anyway" / "Cancel".
- **Disconnect All** runs every `wg-quick down` in one `sudo` call and keeps going if one fails.
- **Time limit**: privileged commands run one at a time, so a stuck `wg-quick` would block every later click. Each `wg-quick` call is stopped after 30 s (typically an endpoint name the DNS server doesn't answer): its stuck child gets `TERM`, `wg-quick` fails and removes the half-configured interface, and the error is shown.
- **Progress**: while a command runs, the menu bar label ends with `…` and the menu shows `⏳ Connecting work…`, followed by the commands waiting their turn. Status checks are not blocked by a running command.
- **Status (wg show)…** runs `sudo wg show` and asks for Touch ID.
- Menu states: ✓ all tunnels of the entry up, – partially up, nothing = down.

## Troubleshooting

- **Nothing happens on click / sudo error**: run the command by hand to see the error, for example `sudo wg-quick up home`.
- **`bash` or `wg: command not found`**: `wg-quick` needs bash 4+ and `wg` in `/opt/zerobrew/bin`, `/opt/homebrew/bin` or `/usr/local/bin`.
- **Touch ID is never offered**: check `/etc/pam.d/sudo_local`. With a closed lid and an external display, only the password works.
- **Tunnel in `/etc/wireguard` missing from the menu or never shown as up**: that directory and its files are usually root-only. The app runs as your user, so it can't list or read them. Make the directory readable and the files yours: `sudo chmod 755 /etc/wireguard && sudo chown $USER /etc/wireguard/*.conf` (keep the files `600`, they contain your private keys). See *Recommended config location*. A tunnel whose config file exists but can't be read shows a warning under its menu entry; clicking the entry offers to fix the ownership (one Touch ID).
- **No DNS after a tunnel went down** (every name fails to resolve): a tunnel with a `DNS =` line sets that server on every network service, and `wg-quick`'s background monitor puts the previous one back when the tunnel goes down. If the monitor was killed (or the Mac restarted with the tunnel up), the tunnel's DNS stays. Check with `networksetup -getdnsservers Wi-Fi` and reset with `networksetup -setdnsservers Wi-Fi Empty` (same for other services).
- **Icon missing**: the menu bar may be full (notch). Hide another icon.

## TODO

### Restore a DNS left by a tunnel

`wg-quick` keeps the previous DNS of each network service only in the memory of its background monitor. If the monitor dies (killed, or the Mac restarted with the tunnel up), nothing puts it back and the tunnel's unreachable DNS stays (see Troubleshooting).

- **Back up before `up`**: before bringing up a tunnel with a `DNS =` line, save the DNS servers and search domains of every network service to a file (e.g. `~/Library/Application Support/WGMenu/dns-backup.json`), so it survives a restart.
- **Detect**: at launch and on each status check, look for a network service whose DNS servers belong to a tunnel that is down, while no active tunnel uses them (e.g. Wi-Fi on `172.17.0.1` with `bolino` down). Wait about 10 s after a tunnel goes down, so `wg-quick` restores it itself in the normal case. At launch no tunnel is up yet, which covers the restart case.
- **Restore**: put back the backup, or automatic DNS (`networksetup -setdnsservers <service> Empty`, same for search domains) when there is none, and post a notification ("bolino's DNS left on Wi-Fi, restored"). No Touch ID needed: `networksetup -setdnsservers` works without `sudo` for an admin user.
- Limits: tunnels brought up outside WGMenu have no backup, so a manually set DNS (e.g. `1.1.1.1`) would be replaced by automatic DNS. A tunnel's DNS set on purpose while it is down would be removed (unlikely with internal addresses).
- The Swift port of `wg-quick` (below) would make this unnecessary, since WGMenu would then handle the DNS itself.

### Drop the wireguard-tools dependency

Goal: no Homebrew, no bash 4+, no `wireguard-tools`, while keeping standard `.conf` files, `sudo` with Touch ID, the ad-hoc signature and a plain `swiftc` build. A Network Extension with WireGuardKit (like the official app) would also remove `sudo`, but it needs a paid Apple developer account, notarization, an Xcode project and VPN profiles instead of `.conf` files, so it is out of scope.

What the app uses today:

- `wg-quick`, a bash script that creates the `utun` interface, applies the config, sets addresses, routes and DNS, runs `PreUp`/`PostUp`/`PreDown`/`PostDown`, and keeps the endpoint route and DNS in place when the network changes (background monitor).
- `wireguard-go`, started by `wg-quick`: the userspace WireGuard implementation.
- `wg`, only for `wg show` (handshakes, endpoints, traffic). It just talks to the UAPI socket `/var/run/wireguard/utunN.sock` with a simple text protocol.

Plan, in steps:

1. **Replace `wg`**: talk to the UAPI socket directly in Swift (`get=1`, then `key=value` lines). The socket is root-owned, so this still goes through `sudo` (or a small helper). The code is reused in step 2.
2. **Replace `wg-quick` with a Swift port and bundle `wireguard-go`**: build `wireguard-go` (MIT, `go build`) into `WGMenu.app/Contents/Resources`, start it on a new `utun`, configure it over UAPI, then set addresses, MTU, routes (`ifconfig`, `route`) and DNS (`networksetup`). Tricky parts: the endpoint route and DNS monitor on network changes, restoring the previous DNS on `down`, and the hooks (run them through `/bin/sh`). Trade-off: we maintain our own `wg-quick`, and `wireguard-go` updates need a rebuild of the app.

Coexistence with `wireguard-tools`: users must be able to keep using `wg` and `wg-quick` alongside WGMenu, on the same `.conf` files. This works if the Swift port follows `wg-quick`'s runtime conventions in `/var/run/wireguard` (cleared at boot):

- `<name>.name`: written by `wg-quick up`, removed by `down`. It holds only the interface name (`utun5`), since macOS picks the `utunN` number. Not to be confused with `/etc/wireguard/<name>.conf`, the config, which the port only reads.
- `utunN.sock`: the UAPI socket, created by `wireguard-go` itself whichever copy runs (bundled or Homebrew).

With both files in place:

- WGMenu sees tunnels brought up by `wg-quick` (it already does: detection is by address on a `utun` interface), and can bring them down. Only tunnels listed in `config.jsonc` are shown.
- `wg show` lists WGMenu's tunnels, `wg show <name>` resolves the name through `<name>.name`, `wg-quick down <name>` brings a WGMenu tunnel down, and `wg-quick up <name>` refuses one that is already up.
- Bringing a tunnel down = removing its socket: `wireguard-go` exits and the interface disappears with most of its routes. Each tool must clean up its own endpoint route and DNS when the interface goes away.
- Before bringing a tunnel up, check `<name>.name` so neither tool brings up the same tunnel twice.
- Uptime could come from the modification date of `<name>.name` instead of when the app first saw the tunnel.
- To test carefully: a `down` from the other tool on a tunnel with `DNS` or an endpoint route (check how `wg-quick down` restores DNS).

### Per-tunnel settings in the `.conf` files

Idea: keep each tunnel's WGMenu settings (`label`, `color`, `auto`) in its own `.conf`, so they travel with the tunnel and the name isn't repeated in `config.jsonc`.

- They must be **comments**: `wg-quick` passes unknown `[Interface]` keys to `wg setconf`, which rejects them, so a plain `Label = WRK` would break the tunnel for every tool. For example:

  ```ini
  [Interface]
  # WGMenu.Label = WRK
  # WGMenu.Color = blue
  # WGMenu.AutoExcept = MyBox, ethernet
  PrivateKey = ...
  ```

- Menu order and `groups` span several tunnels, so they stay in `config.jsonc`. Settings would then live in two places: decide which one wins (probably `config.jsonc` overrides the `.conf`, so existing configs keep working).
- Drawbacks:
  - Cosmetic settings in files that hold private keys (mode `600`); **Edit Config…** would have to open each `.conf`.
  - Settings are lost when the `.conf` is replaced (new file downloaded from the VPN provider) or rewritten: `SaveConfig = true` makes `wg-quick down` rewrite the file without its comments.
  - A root-only `.conf` can't be read, so its settings would be silently ignored (it is already flagged in the menu).
- Errors (unknown `WGMenu.*` key, bad color…) must be reported in the menu like the `config.jsonc` ones, with the `.conf` path.
