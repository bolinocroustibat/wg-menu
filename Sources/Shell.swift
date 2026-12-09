import Foundation

// ---- Shell helpers --------------------------------------------------------

let searchPath = "/opt/zerobrew/bin:/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

func findBinary(_ name: String) -> String {
    for dir in ["/opt/zerobrew/bin", "/opt/homebrew/bin", "/usr/local/bin"] {
        let p = "\(dir)/\(name)"
        if FileManager.default.isExecutableFile(atPath: p) { return p }
    }
    return "/opt/homebrew/bin/\(name)"
}

let wgQuick = findBinary("wg-quick")
let wg = findBinary("wg")

// Askpass helper: password dialog used when Touch ID is cancelled or unavailable
let askpassPath: String = {
    let path = NSTemporaryDirectory() + "wgmenu-askpass.sh"
    let script = """
    #!/bin/sh
    exec /usr/bin/osascript -e 'text returned of (display dialog "WGMenu: administrator password" default answer "" with hidden answer with title "WGMenu" with icon caution)'
    """
    try? script.write(toFile: path, atomically: true, encoding: .utf8)
    try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
    return path
}()

func run(_ exe: String, _ args: [String], env extra: [String: String] = [:]) -> (status: Int32, output: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    var env = ProcessInfo.processInfo.environment
    env["PATH"] = searchPath   // wg-quick needs bash 4+ and wg from the package manager
    for (k, v) in extra { env[k] = v }
    p.environment = env
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
}

// pam_tid skips Touch ID when sudo runs with -A, so authenticate first with a
// plain `sudo -v` (Touch ID, no terminal needed). Its credentials are cached
// for the next sudo call from this process. If Touch ID was cancelled or is
// unavailable, `sudo -A` falls back to the password dialog.
func sudo(_ shellCommand: String) -> (status: Int32, output: String) {
    _ = run("/usr/bin/sudo", ["-v"])
    return run("/usr/bin/sudo", ["-A", "/bin/sh", "-c", "export PATH=\(searchPath)\n\(wgqFunction)\n\(shellCommand)"],
               env: ["SUDO_ASKPASS": askpassPath])
}

// ---- wg-quick with a time limit ---------------------------------------------
//
// `wg-quick up` can hang for minutes, e.g. while `wg` retries an endpoint name
// that the DNS server doesn't answer. Since privileged commands run one at a
// time, that would block every later click. `wgq up|down <conf>` (shell
// function available to sudo() commands) runs wg-quick and, past the limit,
// sends TERM to the stuck processes at the bottom of its process tree, so
// wg-quick fails and its own cleanup removes the half-configured interface.
// The background `route -n monitor` of a tunnel that is already up is spared.
// KILL follows 10 s later if wg-quick is still there.

let wgQuickTimeout = 30   // seconds; a normal `up` takes 1-2 s

let wgqFunction = """
wgq_leaves() {
  local k c
  k=$(pgrep -P "$1")
  if [ -z "$k" ]; then echo "$1"; else for c in $k; do wgq_leaves "$c"; done; fi
}
wgq() {
  '\(wgQuick)' "$@" & wgq_pid=$!
  (
    i=0
    while kill -0 "$wgq_pid" 2>/dev/null; do
      sleep 1 </dev/null >/dev/null 2>&1; i=$((i + 1))
      if [ "$i" -eq \(wgQuickTimeout) ]; then
        n=${2##*/}; echo "wg-quick $1 ${n%.conf}: no result after \(wgQuickTimeout) s, stopped (unreachable DNS or endpoint?)" >&2
      fi
      if [ "$i" -ge \(wgQuickTimeout) ]; then
        for l in $(wgq_leaves "$wgq_pid"); do
          case "$(ps -o command= -p "$l")" in "route -n monitor"*) ;; *) kill -TERM "$l" 2>/dev/null ;; esac
        done
      fi
      [ "$i" -ge \(wgQuickTimeout + 10) ] && kill -KILL "$wgq_pid" 2>/dev/null
    done
  ) &
  wgq_dog=$!
  wait "$wgq_pid"; wgq_rc=$?
  kill "$wgq_dog" 2>/dev/null
  return $wgq_rc
}
"""
