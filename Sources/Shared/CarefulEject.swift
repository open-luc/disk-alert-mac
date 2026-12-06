import AppKit

/// Ejecting a drive that's in use, by quitting what's using it. Used by Quit Apps & Eject in the
/// eject window and by the scheduled eject. Blocking: call it off the main thread.
///
/// Quitting the listed apps once and trying once isn't enough, which is why Quit Apps & Eject used
/// to quit one app per press. When an app quits, its helpers can hold the drive a moment longer;
/// another app may have been reading the drive between scans and only shows up now; and Spotlight
/// or Quick Look often look at the drive as soon as the apps let go. So this works in rounds: quit
/// every app using the drive, wait for all of them, look again, quit anything new, and only give up
/// once a round turns up nothing more it can quit and a few tries over several seconds still fail.
enum CarefulEject {
    struct Outcome {
        var ejected = false
        /// Apps that quit.
        var quit: [String] = []
        /// Apps asked to quit that are still open, usually waiting for you to save.
        var didntQuit: [String] = []
        /// What's still using the drive when it gives up.
        var stillUsing: [DriveUser] = []
        var cancelled = false
    }

    enum Progress {
        /// About to try ejecting, after these apps quit.
        case ejecting(afterQuitting: [String])
        /// Waiting for these apps to quit, `for` seconds so far.
        case quitting([String], for: TimeInterval)
    }

    /// One eject attempt, by device name (disk5): a path would count as looking inside the drive.
    /// Returns whether it's gone, and anything macOS named as the reason it isn't.
    static func tryOnce(_ mountPoint: String) -> (ejected: Bool, dissenters: [DriveUser]) {
        guard VolumeInfo.isMounted(mountPoint) else { return (true, []) }   // gone already
        // The whole disk (disk5) when macOS can say which it is, else the volume (disk5s1).
        guard let disk = VolumeInfo.wholeDisk(atMountPoint: mountPoint) ?? VolumeInfo.device(atMountPoint: mountPoint)
        else { return (!VolumeInfo.isMounted(mountPoint), []) }
        let r = DriveUsers.run("/usr/sbin/diskutil", ["eject", disk])
        if r.status == 0 || !VolumeInfo.isMounted(mountPoint) { return (true, []) }
        return (false, DriveUsers.dissenters(inEjectError: r.output))
    }

    /// A few attempts `gap` seconds apart: parts of macOS often hold a drive for a moment.
    static func tryAFewTimes(_ mountPoint: String, attempts: Int, gap: TimeInterval,
                             cancelled: () -> Bool) -> (ejected: Bool, dissenters: [DriveUser]) {
        var last: (ejected: Bool, dissenters: [DriveUser]) = (false, [])
        for i in 0..<max(1, attempts) {
            if cancelled() { return last }
            if i > 0 { Thread.sleep(forTimeInterval: gap) }
            last = tryOnce(mountPoint)
            if last.ejected { return last }
        }
        return last
    }

    /// Everything using the drive, with what macOS named, once per process.
    static func users(_ mountPoint: String, extra: [DriveUser] = []) -> [DriveUser] {
        var seen = Set<pid_t>()
        return (DriveUsers.scan(mountPoint: mountPoint) + extra).filter { seen.insert($0.id).inserted }
    }

    /// Quits every app using the drive, as many rounds as it takes, then ejects it.
    /// - grace: how long to wait for apps to quit before giving up on them.
    /// - known: what's already known to be using the drive, so the first round needn't look again.
    static func quitAppsAndEject(_ mountPoint: String, known: [DriveUser] = [], grace: TimeInterval,
                                 progress: (Progress) -> Void = { _ in },
                                 cancelled: () -> Bool = { false }) -> Outcome {
        var out = Outcome()
        var asked: [pid_t: NSRunningApplication] = [:]
        var names: [pid_t: String] = [:]
        var current = known

        for round in 0..<6 {
            if cancelled() { out.cancelled = true; return out }
            if round > 0 || current.isEmpty {
                progress(.ejecting(afterQuitting: asked.filter { $0.value.isTerminated }.keys.compactMap { names[$0] }.sorted()))
                // After apps quit, give macOS a few tries before deciding something else holds it.
                let r = tryAFewTimes(mountPoint, attempts: round == 0 ? 1 : 3, gap: 1.5, cancelled: cancelled)
                if r.ejected { out.ejected = true; break }
                current = users(mountPoint, extra: r.dissenters)
            }
            let apps = current.filter { $0.canQuit && asked[$0.id] == nil }
                .compactMap { u -> (DriveUser, NSRunningApplication)? in
                    NSRunningApplication(processIdentifier: u.id).map { (u, $0) }
                }
            if apps.isEmpty {
                if round == 0 { current = [] ; continue }   // nothing to quit: just try ejecting
                break
            }
            // A normal quit, the same as ⌘Q: apps save, or ask to.
            for (u, app) in apps {
                asked[u.id] = app
                names[u.id] = app.localizedName ?? u.name
                app.terminate()
            }
            let started = Date()
            while true {
                if cancelled() { out.cancelled = true; break }
                let open = asked.filter { !$0.value.isTerminated }
                if open.isEmpty { break }
                let waited = Date().timeIntervalSince(started)
                if waited > grace { break }
                progress(.quitting(open.keys.compactMap { names[$0] }.sorted(), for: waited))
                Thread.sleep(forTimeInterval: 0.25)
            }
            if out.cancelled { break }
            if asked.values.contains(where: { !$0.isTerminated }) { break }   // some are waiting to save
            Thread.sleep(forTimeInterval: 0.5)   // let their files close
            current = []
        }

        out.quit = asked.filter { $0.value.isTerminated }.keys.compactMap { names[$0] }.sorted()
        out.didntQuit = asked.filter { !$0.value.isTerminated }.keys.compactMap { names[$0] }.sorted()
        if !out.ejected && !out.cancelled {
            if !out.didntQuit.isEmpty {
                // Nothing to gain from more tries while an app is still open.
                out.stillUsing = users(mountPoint)
            } else {
                let r = tryAFewTimes(mountPoint, attempts: 2, gap: 1.5, cancelled: cancelled)
                out.ejected = r.ejected
                if !r.ejected { out.stillUsing = users(mountPoint, extra: r.dissenters) }
            }
        }
        return out
    }
}

enum EjectWords {
    /// "Preview", "Preview and Pages", "Preview, Pages and Numbers".
    static func list(_ names: [String]) -> String {
        switch names.count {
        case 0: return ""
        case 1: return names[0]
        default: return names.dropLast().joined(separator: ", ") + " and " + names.last!
        }
    }
}
