import Foundation
import IOKit
import IOKit.ps

/// Keeping the Mac awake with the lid closed. The agent asks by writing its process ID to
/// `requestPath` (refreshed every 15 s) and deleting it when it no longer wants that. The lid helper,
/// a small root process, turns lid-close sleep off (pmset disablesleep 1) only while a fresh request
/// from a running Disk Alert agent exists. So normal sleep comes back as soon as the drive ejects, or
/// within seconds if the agent quits or crashes.
enum LidAwake {
    static let helperLabel = "app.diskalert.lidhelper"
    static let folder = "/Library/Application Support/Disk Alert"
    static var requestPath: String {
        ProcessInfo.processInfo.environment["DISKALERT_LID_REQUEST"] ?? folder + "/lid-awake"
    }
    /// A request older than this counts as gone (the agent is stuck).
    static let staleAfter: TimeInterval = 60

    /// Whether the lid is closed. Tests set DISKALERT_TEST_LID to "closed" or "open".
    static var lidClosed: Bool {
        if let t = ProcessInfo.processInfo.environment["DISKALERT_TEST_LID"] { return t == "closed" }
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return false }
        defer { IOObjectRelease(root) }
        let v = IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        return (v as? Bool) ?? false
    }

    /// Battery percentage when running on battery, nil on power (or no battery).
    /// Tests set DISKALERT_TEST_BATTERY to a percentage, which counts as on battery.
    static var batteryPercentOnBattery: Int? {
        if let t = ProcessInfo.processInfo.environment["DISKALERT_TEST_BATTERY"] { return Int(t) }
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?,
              type == kIOPSBatteryPowerValue,
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for source in list {
            guard let d = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  let now = d[kIOPSCurrentCapacityKey] as? Int, let max = d[kIOPSMaxCapacityKey] as? Int, max > 0 else { continue }
            return now * 100 / max
        }
        return nil
    }

    /// Whether macOS says the Mac is hot (serious or critical). Tests set DISKALERT_TEST_HOT=1.
    static var hot: Bool {
        if ProcessInfo.processInfo.environment["DISKALERT_TEST_HOT"] == "1" { return true }
        let s = ProcessInfo.processInfo.thermalState
        return s == .serious || s == .critical
    }
}
