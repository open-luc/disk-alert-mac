import Foundation

// Tests for the parts of Disk Alert that use Foundation only, so they run on any Mac and on Linux:
//   swiftc Sources/Shared/AlertHold.swift Sources/Shared/ReleaseNotes.swift Tests/main.swift -o tests && ./tests

var failures = 0
func check(_ ok: Bool, _ what: String, line: Int = #line) {
    print("\(ok ? "PASS" : "FAIL")  \(what)")
    if !ok { failures += 1; print("      at line \(line)") }
}

let now = Date()
let longAgo = now.addingTimeInterval(-3600)

// MARK: PresenceState

check(PresenceState(wokeAt: longAgo).canAlert(at: now), "awake, unlocked, display on: alerts")
check(PresenceState().canAlert(at: now), "never slept since the agent started: alerts")
check(!PresenceState(asleep: true, wokeAt: longAgo).canAlert(at: now), "asleep: holds")
check(!PresenceState(displayAsleep: true, wokeAt: longAgo).canAlert(at: now), "display off: holds")
check(!PresenceState(locked: true, wokeAt: longAgo).canAlert(at: now), "screen locked: holds")
check(!PresenceState(wokeAt: now.addingTimeInterval(-1)).canAlert(at: now), "1 second after waking: holds")
check(!PresenceState(wokeAt: now.addingTimeInterval(-2.9)).canAlert(at: now), "2.9 seconds after waking: holds")
check(PresenceState(wokeAt: now.addingTimeInterval(-3)).canAlert(at: now), "3 seconds after waking: alerts")

// MARK: AlertHold

do {
    var hold = AlertHold<String>()
    check(hold.add("a", canAlert: true) == ["a"], "nothing waiting and free to alert: delivers at once")
    check(!hold.isHolding, "nothing left waiting afterwards")
}

do {
    var hold = AlertHold<String>()
    check(hold.add("connect", canAlert: false).isEmpty, "can't alert: holds the alert")
    check(hold.isHolding, "reports that it is holding")
    check(hold.release(canAlert: false).isEmpty, "still can't alert: keeps holding")
    check(hold.release(canAlert: true) == ["connect"], "free again: releases the held alert")
    check(!hold.isHolding && hold.release(canAlert: true).isEmpty, "releases it only once")
}

do {
    // Plugged in during sleep, then pulled out before waking: both alerts, in order.
    var hold = AlertHold<String>()
    _ = hold.add("connect", canAlert: false)
    _ = hold.add("unsafe", canAlert: false)
    _ = hold.add("connect again", canAlert: false)
    check(hold.release(canAlert: true) == ["connect", "unsafe", "connect again"], "releases held alerts in the order they happened")
}

do {
    // A new alert arriving just as alerting becomes possible must not overtake the held ones.
    var hold = AlertHold<String>()
    _ = hold.add("older", canAlert: false)
    check(hold.add("newer", canAlert: true) == ["older", "newer"], "a new alert never overtakes held ones")
}

// MARK: The scenario that was reported

do {
    // Drive plugged in while asleep; the Mac wakes to the lock screen; the user unlocks.
    var state = PresenceState(asleep: true, displayAsleep: true, wokeAt: longAgo)
    var hold = AlertHold<String>()
    let pluggedIn = now
    check(hold.add("SSD connected", canAlert: state.canAlert(at: pluggedIn)).isEmpty, "plugged in during sleep: held")

    let wake = now.addingTimeInterval(60)
    state.asleep = false; state.displayAsleep = false; state.locked = true; state.wokeAt = wake
    check(hold.release(canAlert: state.canAlert(at: wake.addingTimeInterval(0.5))).isEmpty, "woken to the lock screen: still held")

    state.locked = false
    let unlocked = wake.addingTimeInterval(1)
    check(hold.release(canAlert: state.canAlert(at: unlocked)).isEmpty, "unlocked within 3 seconds of waking: still held")
    check(hold.release(canAlert: state.canAlert(at: wake.addingTimeInterval(3))) == ["SSD connected"],
          "3 seconds after waking and unlocked: alert plays")
}

// MARK: ReleaseNotes

do {
    // An alpha's notes as CI writes them today, and as older alphas had them.
    let alpha = """
    Alpha build from `claude/kind-shannon-iux7fv`. Not fully tested and may be incomplete.

    ## Changes not yet in a public release
    - Offer Try Again when a drive can't be ejected
    - Hold alerts until the Mac is awake and unlocked
    """
    let plain = ReleaseNotes.plain(alpha)
    check(plain == "Changes not yet in a public release:\n• Offer Try Again when a drive can't be ejected\n• Hold alerts until the Mac is awake and unlocked",
          "alpha notes: heading, bullets, and no repeated \"not fully tested\" line")
    check(!plain.contains("#") && !plain.contains("`"), "no Markdown marks left in alpha notes")
}

do {
    let release = """
    ## What's new
    - Show what's using a drive that won't eject

    ## Install
    Download **Disk-Alert-0.5.0.dmg**, open it and drag Disk Alert into Applications.
    """
    check(ReleaseNotes.plain(release) == "What's new:\n• Show what's using a drive that won't eject",
          "public release notes: the Install section is left out")
}

do {
    check(ReleaseNotes.plain("Some **bold** and __more__ text") == "Some bold and more text", "bold marks dropped")
    check(ReleaseNotes.plain("") == "", "empty notes stay empty")
    let long = (1...100).map { "- Change number \($0)" }.joined(separator: "\n")
    let cut = ReleaseNotes.plain(long, limit: 120)
    check(cut.count <= 122 && cut.hasSuffix("\n…") && cut.hasPrefix("• Change number 1\n"), "long notes are cut at a line and end with …")
}

do {
    let notes = "## What's new\n- Something\n\n<!-- source: 3f9a0c1d -->\n"
    check(ReleaseNotes.sourceHash(in: notes) == "3f9a0c1d", "reads the source fingerprint from release notes")
    check(ReleaseNotes.sourceHash(in: "## What's new\n- Something") == nil, "no fingerprint in older notes")
    check(ReleaseNotes.plain(notes) == "What's new:\n• Something", "the fingerprint never shows in the notes")
}

// MARK: Overnight

do {
    var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "America/Toronto")!
    func at(_ d: Int, _ h: Int, _ m: Int) -> Date { cal.date(from: DateComponents(year: 2026, month: 12, day: d, hour: h, minute: m))! }
    check(Overnight.next(minutes: 120, after: at(5, 23, 0), calendar: cal) == at(6, 2, 0), "11 PM, eject at 2 AM: tonight, 3 hours away")
    check(Overnight.next(minutes: 120, after: at(6, 1, 59), calendar: cal) == at(6, 2, 0), "1:59 AM: in a minute")
    check(Overnight.next(minutes: 120, after: at(6, 2, 0), calendar: cal) == at(7, 2, 0), "exactly 2 AM, once it has run: tomorrow night")
    check(Overnight.next(minutes: 23 * 60 + 30, after: at(5, 9, 0), calendar: cal) == at(5, 23, 30), "11:30 PM, asked in the morning: tonight")

    let due = at(6, 2, 0), idle = 3600.0
    check(Overnight.decide(due: due, now: at(6, 1, 0), warned: false, idleFor: idle) == .wait, "an hour before: nothing yet")
    check(Overnight.decide(due: due, now: at(6, 1, 56), warned: false, idleFor: idle) == .warn, "4 minutes before: warns, with Skip Tonight")
    check(Overnight.decide(due: due, now: at(6, 1, 57), warned: true, idleFor: idle) == .wait, "warns only once")
    check(Overnight.decide(due: due, now: at(6, 2, 0), warned: true, idleFor: idle) == .run, "on time, nobody at the Mac: ejects")
    check(Overnight.decide(due: due, now: at(6, 2, 9), warned: true, idleFor: idle) == .run, "a few minutes late (the timer, a dark wake): still ejects")
    check(Overnight.decide(due: due, now: at(6, 8, 30), warned: true, idleFor: idle) == .skipMissed,
          "asleep at 2 AM, woken at 8:30: never ejects under you")
    check(Overnight.decide(due: due, now: at(6, 2, 0), warned: true, idleFor: 10) == .postpone(at(6, 2, 15)),
          "someone typing at 2 AM: waits 15 minutes")

    check(Overnight.covers(driveID: "A", isDiskImage: false, chosen: []), "every drive: covers a drive")
    check(!Overnight.covers(driveID: "A", isDiskImage: true, chosen: []), "never a disk image")
    check(Overnight.covers(driveID: "A", isDiskImage: false, chosen: ["A"]) && !Overnight.covers(driveID: "B", isDiskImage: false, chosen: ["A"]),
          "chosen drives only: just those")

    print("Lid closed: when to eject and sleep")
    check(Overnight.lidDanger(lidClosed: true, batteryOnBattery: 19, hot: false) == .lowBattery(19), "lid closed, battery at 19%: ejects")
    check(Overnight.lidDanger(lidClosed: true, batteryOnBattery: 20, hot: false) == nil, "lid closed, battery at 20%: stays awake")
    check(Overnight.lidDanger(lidClosed: true, batteryOnBattery: nil, hot: false) == nil, "lid closed, on power: stays awake")
    check(Overnight.lidDanger(lidClosed: true, batteryOnBattery: nil, hot: true) == .hot, "lid closed, hot: ejects")
    check(Overnight.lidDanger(lidClosed: false, batteryOnBattery: 5, hot: true) == nil, "lid open: never (someone is there)")
}

print(failures == 0 ? "\nAll tests passed." : "\n\(failures) test(s) failed.")
exit(failures == 0 ? 0 : 1)
