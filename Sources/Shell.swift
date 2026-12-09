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

// With a timeout, the process is terminated if it is still running after that many seconds
func run(_ exe: String, _ args: [String], env extra: [String: String] = [:],
         timeout: TimeInterval? = nil) -> (status: Int32, output: String) {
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
    if let t = timeout {
        DispatchQueue.global().asyncAfter(deadline: .now() + t) { if p.isRunning { p.terminate() } }
    }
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
    return run("/usr/bin/sudo", ["-A", "/bin/sh", "-c", "export PATH=\(searchPath); \(shellCommand)"],
               env: ["SUDO_ASKPASS": askpassPath])
}
