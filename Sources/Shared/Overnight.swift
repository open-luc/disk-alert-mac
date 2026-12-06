import Foundation

// Keeping the Mac awake while a drive is connected, and ejecting drives at a set time.
//
// Why: a Mac that sleeps with a drive plugged in powers its USB ports down, and when it wakes
// (often by itself, several times a night) the drive can drop off and come back. macOS sees that
// as the drive being pulled out without ejecting, which can damage an exFAT or FAT drive. Kept
// awake, the drive stays connected. Ejected on schedule, it's safely closed before the Mac sleeps.
//
// Foundation only, so the unit tests can check it on its own.

/// What a scheduled eject does when something is using the drive.
enum ScheduledEjectMode: String, Codable, CaseIterable, Identifiable {
    /// Quits the apps using it (they save, or ask to); anything that won't let go is force ejected.
    case quitThenForce
    /// Leaves the drive alone if anything is using it, and says so.
    case onlyIfFree

    var id: String { rawValue }

    var title: String {
        switch self {
        case .quitThenForce: return "Quit apps, then force eject if needed"
        case .onlyIfFree: return "Only if nothing is using the drive"
        }
    }

    var detail: String {
        switch self {
        case .quitThenForce:
            return "Apps quit normally and ask to save. Anything still using the drive after a minute is force ejected. The drive is still closed properly, which is far safer than it dropping off."
        case .onlyIfFree:
            return "If anything is using the drive, it stays connected and you get a notification."
        }
    }
}

enum Overnight {
    /// How late a scheduled eject can still run. A Mac asleep at the set time that wakes hours later
    /// (usually when you sit back down at it) must not eject the drive out from under you.
    static let lateLimit: TimeInterval = 10 * 60
    /// The warning before a scheduled eject, with Skip Tonight on it.
    static let warningAhead: TimeInterval = 5 * 60
    /// Someone typed or moved the mouse this recently: they're using the Mac, so the eject waits.
    static let activeWithin: TimeInterval = 2 * 60
    /// How long it waits each time before trying again.
    static let postpone: TimeInterval = 15 * 60

    /// Whether the overnight options cover this drive. `chosen` empty means every drive.
    /// Disk images are never covered: they can't drop off, and nobody needs the Mac kept awake for one.
    static func covers(driveID: String, isDiskImage: Bool, chosen: [String]) -> Bool {
        if isDiskImage { return false }
        return chosen.isEmpty || chosen.contains(driveID)
    }

    /// The next time it's `minutes` past midnight, strictly after `now`.
    static func next(minutes: Int, after now: Date, calendar: Calendar = .current) -> Date {
        let m = ((minutes % 1440) + 1440) % 1440
        var c = calendar.dateComponents([.year, .month, .day], from: now)
        c.hour = m / 60; c.minute = m % 60; c.second = 0
        let today = calendar.date(from: c) ?? now
        if today > now { return today }
        return calendar.date(byAdding: .day, value: 1, to: today) ?? today.addingTimeInterval(86_400)
    }

    /// What to do with a scheduled eject that was due at `due`, now.
    enum Decision: Equatable {
        case wait                 // not yet
        case warn                 // a few minutes ahead: say it's coming
        case run
        case postpone(Date)       // someone is using the Mac: try again later
        case skipMissed           // the Mac was asleep at the time, and it's long past
    }

    static func decide(due: Date, now: Date, warned: Bool, idleFor: TimeInterval) -> Decision {
        if now < due {
            return (!warned && due.timeIntervalSince(now) <= warningAhead) ? .warn : .wait
        }
        if now.timeIntervalSince(due) > lateLimit { return .skipMissed }
        if idleFor < activeWithin { return .postpone(now.addingTimeInterval(postpone)) }
        return .run
    }

    /// "2:00 AM", in the user's own time format.
    static func clock(minutes: Int, calendar: Calendar = .current) -> String {
        let m = ((minutes % 1440) + 1440) % 1440
        var c = DateComponents(); c.hour = m / 60; c.minute = m % 60
        let date = calendar.date(from: c) ?? Date()
        return date.formatted(date: .omitted, time: .shortened)
    }

    // MARK: Lid closed

    /// Below this battery level (on battery), a Mac kept awake with its lid closed ejects and sleeps.
    static let lowBattery = 20

    /// Why a Mac kept awake with its lid closed should eject its drives and sleep, or nil if it's fine.
    /// Only while the lid is closed: with it open, someone is there and macOS handles low battery.
    static func lidDanger(lidClosed: Bool, batteryOnBattery: Int?, hot: Bool) -> LidDanger? {
        guard lidClosed else { return nil }
        if let b = batteryOnBattery, b < lowBattery { return .lowBattery(b) }
        if hot { return .hot }
        return nil
    }
}

enum LidDanger: Equatable {
    case lowBattery(Int)
    case hot

    /// "Battery at 18%", for the notification title.
    var title: String {
        switch self {
        case .lowBattery(let p): return "Battery at \(p)%"
        case .hot: return "Mac is getting hot"
        }
    }

    /// "the battery was low", for the eject alert.
    var reason: String {
        switch self {
        case .lowBattery: return "the battery was low"
        case .hot: return "the Mac was getting hot"
        }
    }
}
