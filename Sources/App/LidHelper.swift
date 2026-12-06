import Foundation

/// The small background helper that keeps a MacBook awake with its lid closed (pmset disablesleep).
/// It runs as root, so installing it asks for the admin password once. See Sources/LidHelper.
enum LidHelper {
    static let label = LidAwake.helperLabel
    static let installedBinary = "/Library/PrivilegedHelperTools/\(label)"
    static let installedPlist = "/Library/LaunchDaemons/\(label).plist"

    static var bundledBinary: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/DiskAlertLidHelper") }
    static var installScript: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/LidHelper/install.sh") }

    static var isInstalled: Bool {
        FileManager.default.fileExists(atPath: installedBinary) && FileManager.default.fileExists(atPath: installedPlist)
    }

    /// Installed, but a different version from the one in this copy of Disk Alert.
    static var needsUpdate: Bool {
        isInstalled && !FileManager.default.contentsEqual(atPath: installedBinary, andPath: bundledBinary.path)
    }

    /// Installs (or updates) the helper. macOS asks for the admin password. Calls back on the main
    /// thread with nil when it worked, or why not ("" when the password dialog was cancelled).
    static func install(done: @escaping (String?) -> Void) {
        run(["install", bundledBinary.path, NSUserName()], done: done)
    }

    /// Removes the helper and puts normal lid-close sleep back. Asks for the admin password too.
    static func uninstall(done: @escaping (String?) -> Void) {
        run(["uninstall"], done: done)
    }

    private static func quoted(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    private static func run(_ args: [String], done: @escaping (String?) -> Void) {
        let command = ([installScript.path] + args).map(quoted).joined(separator: " ")
        let script = """
        do shell script "/bin/bash " & \(appleString(command)) with prompt \
        "Disk Alert needs your password once, to keep the Mac awake with the lid closed while a drive is connected." \
        with administrator privileges
        """
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", script]
            let err = Pipe()
            p.standardError = err
            p.standardOutput = Pipe()
            var result: String?
            do {
                try p.run(); p.waitUntilExit()
                let text = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                if p.terminationStatus != 0 {
                    result = text.contains("-128") ? "" : text.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            } catch {
                result = error.localizedDescription
            }
            DispatchQueue.main.async { done(result) }
        }
    }

    /// An AppleScript string literal.
    private static func appleString(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}
