import Darwin
import Foundation

// Disk Alert's lid helper. Runs as root (a LaunchDaemon installed with the admin password) and does
// one thing: turns lid-close sleep off (pmset disablesleep 1) while the Disk Alert agent asks for it,
// and back on the moment it stops asking, quits, crashes or gets stuck.
// The agent asks by writing its process ID to the request file and rewriting it every 15 seconds.
// Checked every second. Nothing else is read or run.
//
// While it keeps lid-close sleep off, it also checks every 2 seconds that it still is: macOS puts it
// back on by itself sometimes, for example when the charger is plugged in or unplugged.
//
// For the tests (run as a normal user): DISKALERT_LID_REQUEST, DISKALERT_HELPER_PMSET (a stand-in
// for /usr/bin/pmset), DISKALERT_HELPER_READ (a file to read instead of `pmset -g`) and
// DISKALERT_HELPER_MARK replace the real paths.

let env = ProcessInfo.processInfo.environment
let requestPath = env["DISKALERT_LID_REQUEST"] ?? "/Library/Application Support/Disk Alert/lid-awake"
let pmsetPath = env["DISKALERT_HELPER_PMSET"] ?? "/usr/bin/pmset"
/// Exists while this helper has lid-close sleep turned off, so after a restart it knows to turn it
/// back on (and leaves alone a setting someone made by hand).
let markPath = env["DISKALERT_HELPER_MARK"] ?? "/var/db/app.diskalert.lidhelper.on"
let readPath = env["DISKALERT_HELPER_READ"]
let staleAfter: TimeInterval = 60

func log(_ s: String) {
    let stamp = ISO8601DateFormatter().string(from: Date())
    FileHandle.standardError.write(Data("\(stamp) \(s)\n".utf8))
}

/// The agent's process ID, if a fresh request from a running Disk Alert agent exists.
func requester() -> pid_t? {
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: requestPath),
          let modified = attrs[.modificationDate] as? Date,
          Date().timeIntervalSince(modified) < staleAfter,
          let text = try? String(contentsOfFile: requestPath, encoding: .utf8),
          let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1,
          kill(pid, 0) == 0 || errno == EPERM else { return nil }
    // The process with that ID must really be the agent (an ID can be reused after a crash).
    var buffer = [CChar](repeating: 0, count: 4096)
    guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
    let path = String(cString: buffer)
    return (path as NSString).lastPathComponent == "DiskAlertAgent" ? pid : nil
}

func setLidSleep(off: Bool) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: pmsetPath)
    p.arguments = ["-a", "disablesleep", off ? "1" : "0"]
    do { try p.run(); p.waitUntilExit() } catch { log("pmset failed: \(error)"); return }
    if off { FileManager.default.createFile(atPath: markPath, contents: nil) }
    else { try? FileManager.default.removeItem(atPath: markPath) }
    log(off ? "Lid-close sleep off (Disk Alert agent \(requester().map(String.init) ?? "?"))" : "Lid-close sleep back on")
}

/// Whether lid-close sleep is off right now, from `pmset -g` ("SleepDisabled  1"). Nil if unreadable.
func sleepDisabledNow() -> Bool? {
    var text: String?
    if let readPath {
        text = try? String(contentsOfFile: readPath, encoding: .utf8)
    } else {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        p.arguments = ["-g"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)
        p.waitUntilExit()
    }
    guard let line = text?.split(separator: "\n").first(where: { $0.contains("SleepDisabled") }),
          let value = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).last else { return nil }
    return value == "1"
}

var isOff = FileManager.default.fileExists(atPath: markPath)
var lastVerified = Date.distantPast
log("Started\(isOff ? " (lid-close sleep was left off)" : "")")

func check() {
    let want = requester() != nil
    if want != isOff {
        setLidSleep(off: want)
        isOff = want
        lastVerified = Date()
    } else if want, Date().timeIntervalSince(lastVerified) >= 2 {
        lastVerified = Date()
        if sleepDisabledNow() == false {
            log("macOS turned lid-close sleep back on (charger plugged or unplugged?): turning it off again")
            setLidSleep(off: true)
        }
    }
}

var signalKeep: [DispatchSourceSignal] = []
// Stopping the helper (or uninstalling it) always puts normal sleep back.
for sig in [SIGTERM, SIGINT, SIGHUP] {
    signal(sig, SIG_IGN)
    let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    s.setEventHandler {
        if isOff { setLidSleep(off: false) }
        exit(0)
    }
    s.resume()
    signalKeep.append(s)
}

let timer = DispatchSource.makeTimerSource(queue: .main)
timer.schedule(deadline: .now(), repeating: 1)
timer.setEventHandler(handler: check)
timer.resume()
dispatchMain()
