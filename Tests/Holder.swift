import AppKit

// A stand-in for an app using a drive, for scripts/test.sh. Built into small .app bundles with
// different names, so each counts as its own app, the way Preview and Pages would.
//   Holder <file> [--open-after <seconds>] [--refuse-quit] [--helper <seconds>]
//   --open-after: opens the file only after that long, like an app that starts reading the drive
//                 after Disk Alert has already looked at what's using it.
//   --refuse-quit: says no to quitting, like an app showing "Do you want to save?".
//   --helper:      starts a helper process that keeps the file open that long after the app quits.
// Writes its process ID next to the file as <file>.pid once the file is open.

final class Delegate: NSObject, NSApplicationDelegate {
    var handle: FileHandle?
    let args = CommandLine.arguments

    func value(_ flag: String) -> String? {
        guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        let path = args.count > 1 ? args[1] : ""
        let delay = Double(value("--open-after") ?? "0") ?? 0
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            FileManager.default.createFile(atPath: path, contents: Data("held".utf8))
            self.handle = FileHandle(forWritingAtPath: path)
            if let seconds = self.value("--helper") {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
                p.arguments = ["-c", "import sys,time,os\nf=open(sys.argv[1]);ppid=os.getppid()\nwhile os.getppid()==ppid: time.sleep(0.1)\ntime.sleep(float(sys.argv[2]))",
                               path, seconds]
                try? p.run()
            }
            try? "\(getpid())".write(toFile: path + ".pid", atomically: true, encoding: .utf8)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        args.contains("--refuse-quit") ? .terminateCancel : .terminateNow
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = Delegate()
app.delegate = delegate
app.run()
