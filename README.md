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
- **Status (wg show)…** runs `sudo wg show` and asks for Touch ID.
- Menu states: ✓ all tunnels of the entry up, – partially up, nothing = down.

## Troubleshooting

- **Nothing happens on click / sudo error**: run the command by hand to see the error, for example `sudo wg-quick up home`.
- **`bash` or `wg: command not found`**: `wg-quick` needs bash 4+ and `wg` in `/opt/zerobrew/bin`, `/opt/homebrew/bin` or `/usr/local/bin`.
- **Touch ID is never offered**: check `/etc/pam.d/sudo_local`. With a closed lid and an external display, only the password works.
- **Tunnel in `/etc/wireguard` missing from the menu or never shown as up**: that directory and its files are usually root-only. The app runs as your user, so it can't list or read them. Make the directory readable and the files yours: `sudo chmod 755 /etc/wireguard && sudo chown $USER /etc/wireguard/*.conf` (keep the files `600`, they contain your private keys). See *Recommended config location*. A tunnel whose config file exists but can't be read shows a warning under its menu entry; clicking the entry offers to fix the ownership (one Touch ID).
- **Icon missing**: the menu bar may be full (notch). Hide another icon.
