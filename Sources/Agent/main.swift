import Cocoa
import DiskArbitration
import IOKit.pwr_mgt
import UserNotifications

// The background agent. It runs as a tiny, windowless process started by launchd,
// watches drives with Disk Arbitration and posts the notifications. It keeps running
// when the Disk Alert menu bar app is closed.

struct Volume {
    let bsd: String
    let id: String
    let name: String
    let url: URL
    let format: String
    let category: DriveCategory
}

enum Event { case connect, eject, unsafe }

final class Monitor: NSObject, UNUserNotificationCenterDelegate {
    private var session: DASession?
    private var mounted: [String: Volume] = [:]      // keyed by BSD name, e.g. disk5s1
    private var ejectRequested: Set<String> = []
    private var ready = false
    private var players: [NSSound] = []

    // See AlertHold: alerts wait until someone is back at the Mac.
    private var asleep = false
    private var wokeAt = Date.distantPast
    private var hold = AlertHold<(event: Event, vol: Volume, date: Date)>()
    private var holdTimer: Timer?

    // Overnight: keeping the Mac awake and the scheduled eject (see Overnight).
    /// What the eject alert says instead of "Safe to unplug", by mount point: set for a scheduled eject.
    private var ejectNote: [String: String] = [:]
    private var awakeAssertion: IOPMAssertionID?
    private var awakeFor: [String] = []
    private var ejectDue: Date?
    private var ejectDueMinutes: Int?
    private var warned = false
    private var toldPostponed = false
    private var scheduledRunning = false
    private var overnightTimer: Timer?
    /// Asking the lid helper to keep the Mac awake with the lid closed (see LidAwake).
    private var lidRequested = false
    private var lidRequestFailed = false
    /// The low-battery or heat eject: running (keep the Mac awake until the drives are off), or done
    /// (let it sleep, until the lid opens or the danger passes).
    private enum LidGuard { case idle, running, done }
    private var lidGuard = LidGuard.idle
    /// For the tests: disk images count as drives here, since a test can't plug a drive in, and real
    /// drives don't count at all.
    private let imagesCount = ProcessInfo.processInfo.environment["DISKALERT_TEST_IMAGES_COUNT"] == "1"

    func start() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }

        guard let session = DASessionCreate(kCFAllocatorDefault) else { return }
        self.session = session
        let ctx = Unmanaged.passUnretained(self).toOpaque()

        DARegisterDiskAppearedCallback(session, nil, { disk, ctx in
            Monitor.from(ctx).update(disk)
        }, ctx)
        DARegisterDiskDescriptionChangedCallback(session, nil, kDADiskDescriptionWatchVolumePath.takeUnretainedValue(), { disk, _, ctx in
            Monitor.from(ctx).update(disk)
        }, ctx)
        DARegisterDiskDisappearedCallback(session, nil, { disk, ctx in
            Monitor.from(ctx).disappeared(disk)
        }, ctx)
        // Called when anything asks the system to unmount a volume (Finder eject,
        // the Disk Alert menu, diskutil). Pulling the cable never asks, which is how
        // an unsafe removal is told apart from a proper eject.
        DARegisterDiskUnmountApprovalCallback(session, nil, { disk, ctx in
            Monitor.from(ctx).unmountRequested(disk)
            return nil
        }, ctx)

        DASessionScheduleWithRunLoop(session, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        watchSleepAndLock()
        startOvernight()

        // Drives already plugged in when the agent starts are noted silently.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.ready = true }
    }

    static func from(_ ctx: UnsafeMutableRawPointer?) -> Monitor {
        Unmanaged<Monitor>.fromOpaque(ctx!).takeUnretainedValue()
    }

    // MARK: Disk events

    private func bsdName(_ disk: DADisk) -> String? {
        guard let c = DADiskGetBSDName(disk) else { return nil }
        return String(cString: c)
    }

    private func volume(for disk: DADisk) -> Volume? {
        guard let bsd = bsdName(disk),
              let desc = DADiskCopyDescription(disk) as? [String: Any],
              let url = desc[kDADiskDescriptionVolumePathKey as String] as? URL,
              url.path.hasPrefix("/Volumes/") else { return nil }

        let model = ((desc[kDADiskDescriptionDeviceModelKey as String] as? String) ?? "")
            .trimmingCharacters(in: .whitespaces)
        let proto = (desc[kDADiskDescriptionDeviceProtocolKey as String] as? String) ?? ""
        let isImage = model == "Disk Image"

        // A built-in SD card slot reports as an internal device, so internal media still
        // counts when it is removable or ejectable. Only fixed internal disks are skipped.
        let internalDrive = (desc[kDADiskDescriptionDeviceInternalKey as String] as? Bool) ?? false
        let removable = (desc[kDADiskDescriptionMediaRemovableKey as String] as? Bool) ?? false
        let ejectable = (desc[kDADiskDescriptionMediaEjectableKey as String] as? Bool) ?? false
        if internalDrive && !isImage && !removable && !ejectable { return nil }

        let name = (desc[kDADiskDescriptionVolumeNameKey as String] as? String) ?? url.lastPathComponent
        let id = VolumeInfo.uuid(from: desc) ?? name
        let kind = (desc[kDADiskDescriptionVolumeKindKey as String] as? String) ?? ""
        let category = DriveCategory.classify(isImage: isImage, deviceProtocol: proto, model: model)
        return Volume(bsd: bsd, id: id, name: name, url: url, format: VolumeInfo.formatName(kind), category: category)
    }

    func update(_ disk: DADisk) {
        guard let bsd = bsdName(disk) else { return }
        if let vol = volume(for: disk) {
            if mounted[bsd] == nil {
                mounted[bsd] = vol
                // Drives already plugged in when the agent starts make no sound, but they still
                // go in the drive list, so nobody has to unplug a drive to set its sounds.
                remember(vol)
                if ready { report(.connect, vol) }
                updateKeepAwake()
            }
        } else if let vol = mounted.removeValue(forKey: bsd) {
            // The volume is no longer mounted.
            let proper = ejectRequested.remove(bsd) != nil || vol.category == .diskImage
            report(proper ? .eject : .unsafe, vol)
            updateKeepAwake()
        }
    }

    func disappeared(_ disk: DADisk) {
        guard let bsd = bsdName(disk) else { return }
        ejectRequested.remove(bsd)
        if let vol = mounted.removeValue(forKey: bsd) {
            // Gone while still mounted: unplugged without ejecting.
            report(vol.category == .diskImage ? .eject : .unsafe, vol)
            updateKeepAwake()
        }
    }

    private func remember(_ vol: Volume) {
        guard vol.category != .diskImage else { return }
        let d = details(vol)
        Store.remember(KnownDrive(id: vol.id, name: vol.name, format: d.format, capacity: d.total,
                                  lastSeen: Date(), category: vol.category))
    }

    // MARK: Sleep, wake and the lock screen

    private func watchSleepAndLock() {
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.asleep = true
        }
        ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.asleep = false
            self?.wokeAt = Date()
            self?.deliverHeld()
        }
        ws.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.deliverHeld()
        }
        // Distributed notifications wait while an app is inactive unless told not to, and this agent
        // is never active, so both ask for immediate delivery.
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(self, selector: #selector(screenUnlocked), name: Notification.Name("com.apple.screenIsUnlocked"),
                        object: nil, suspensionBehavior: .deliverImmediately)
        dnc.addObserver(self, selector: #selector(forceEjectComing(_:)), name: ForceEject.notice,
                        object: nil, suspensionBehavior: .deliverImmediately)
    }

    @objc private func screenUnlocked() {
        // Nobody unlocks a sleeping Mac, so a missed wake notification can't hold alerts forever.
        asleep = false
        deliverHeld()
    }

    /// Disk Alert's Force Eject is about to unmount this drive. That's an eject, not an unplug,
    /// so every volume on the drive is marked the way a normal eject request marks it.
    @objc private func forceEjectComing(_ note: Notification) {
        guard let path = note.object as? String,
              let bsd = mounted.first(where: { $0.value.url.path == path })?.key else { return }
        let disk = VolumeInfo.wholeDisk(atMountPoint: path) ?? bsd
        for other in mounted.keys where other == bsd || other.hasPrefix(disk + "s") {
            ejectRequested.insert(other)
            FileHandle.standardError.write(Data("Force eject: \(other) counts as ejected\n".utf8))
        }
    }

    private var displayAsleep: Bool {
        CGDisplayIsAsleep(CGMainDisplayID()) != 0
    }

    /// Whether the screen is locked, or another user is using the Mac.
    private var sessionLocked: Bool {
        guard let info = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        let locked = (info["CGSSessionScreenIsLocked"] as? Bool) ?? false
        let onConsole = (info["kCGSSessionOnConsoleKey"] as? Bool) ?? true
        return locked || !onConsole
    }

    private var canAlertNow: Bool {
        PresenceState(asleep: asleep, displayAsleep: displayAsleep, locked: sessionLocked, wokeAt: wokeAt).canAlert()
    }

    /// Alerts now, or holds the alert until the Mac is awake and unlocked.
    private func report(_ event: Event, _ vol: Volume) {
        deliver(hold.add((event, vol, Date()), canAlert: canAlertNow))
        // The wake and unlock notifications are the main signal; this catches anything they
        // miss and waits out the moments right after waking.
        if hold.isHolding && holdTimer == nil {
            holdTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                self?.deliverHeld()
            }
        }
    }

    private func deliverHeld() {
        deliver(hold.release(canAlert: canAlertNow))
    }

    private func deliver(_ items: [(event: Event, vol: Volume, date: Date)]) {
        if !hold.isHolding {
            holdTimer?.invalidate()
            holdTimer = nil
        }
        for item in items { fire(item.event, item.vol, at: item.date) }
    }

    func unmountRequested(_ disk: DADisk) {
        if let bsd = bsdName(disk) { ejectRequested.insert(bsd) }
    }

    // MARK: Notifications

    private func details(_ vol: Volume) -> (info: String, format: String, total: Int64) {
        let space = VolumeInfo.space(atMountPoint: vol.url.path)
        let total = space?.total ?? 0
        let free = space?.free ?? 0
        let format = vol.format
        var parts: [String] = []
        if total > 0 { parts.append("\(Format.bytes(free)) free of \(Format.bytes(total))") }
        if !format.isEmpty { parts.append(format) }
        return (parts.joined(separator: " · "), format, total)
    }

    /// Posts the alert for something that happened at `date`.
    func fire(_ event: Event, _ vol: Volume, at date: Date) {
        let s = Store.settings
        guard s.enabled else { return }

        var body = ""
        switch event {
        case .connect:
            // Free space, then format, then the time it happened, last. The time is there because
            // macOS shows none on its newest notifications, and an alert held while the Mac slept
            // arrives after the drive was actually plugged in.
            let info = s.showInfo ? details(vol).info : ""
            body = info.isEmpty ? Self.time(date) : "\(info) · \(Self.time(date))"
            Store.log(HistoryEvent(date: date, name: vol.name, kind: .connected))
        case .eject:
            // A disk image has nothing to unplug.
            body = (ejectNote.removeValue(forKey: vol.url.path) ?? (vol.category == .diskImage ? "Disk image closed" : "Safe to unplug"))
                + " · \(Self.time(date))"
            Store.log(HistoryEvent(date: date, name: vol.name, kind: .ejected))
        case .unsafe:
            body = "Unplugged \(Self.stamp(date)) without ejecting. Files may be damaged."
            Store.log(HistoryEvent(date: date, name: vol.name, kind: .unsafe))
        }

        // Sound: an unplugged warning always uses its own sound, even for a muted drive.
        let soundName: String
        if event == .unsafe {
            soundName = s.unsafeSound
        } else {
            soundName = s.resolvedSound(connect: event == .connect, driveID: vol.id, category: vol.category)
            if soundName == "Mute" { return }
        }

        let content = UNMutableNotificationContent()
        switch event {
        case .connect: content.title = s.connectTitle
        case .eject: content.title = s.ejectTitle
        case .unsafe: content.title = s.unsafeTitle
        }
        content.subtitle = vol.name
        content.body = body
        var info: [String: Any] = ["drive": vol.id, "kind": Self.kind(event)]
        if event == .connect { info["path"] = vol.url.path }
        content.userInfo = info

        if soundName != "Off", let file = Sounds.url(for: soundName) {
            if s.playSoundDirectly {
                play(file)
            } else {
                content.sound = UNNotificationSound(named: UNNotificationSoundName(file.lastPathComponent))
            }
        }

        // Also written to the agent's log, where the tests read it (launchd discards it otherwise).
        FileHandle.standardError.write(Data("Notification: \(content.title) | \(content.subtitle) | \(content.body)\n".utf8))
        post(content, replacingFor: event == .unsafe ? nil : vol.id)

        if event == .connect && s.openInFinder && VolumeInfo.isMounted(vol.url.path) {
            showInFinder(vol.url)
        }
    }

    private static func kind(_ event: Event) -> String {
        switch event {
        case .connect: return "connect"
        case .eject: return "eject"
        case .unsafe: return "unsafe"
        }
    }

    /// "on Oct 26 at 3:42 PM", in the user's own date and time format.
    /// "3:42 PM" today, "Yesterday, 11:58 PM", or "Nov 18, 9:05 AM", in the user's own format.
    static func time(_ date: Date, now: Date = Date()) -> String {
        let clock = date.formatted(date: .omitted, time: .shortened)
        let calendar = Calendar.current
        if calendar.isDate(date, inSameDayAs: now) { return clock }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return "Yesterday, \(clock)"
        }
        return "\(date.formatted(.dateTime.month(.abbreviated).day())), \(clock)"
    }

    private static func stamp(_ date: Date) -> String {
        "on \(date.formatted(.dateTime.month(.abbreviated).day())) at \(date.formatted(date: .omitted, time: .shortened))"
    }

    /// Posts a notification. With a drive ID, that drive's earlier "connected" and "ejected"
    /// notifications are cleared first, so Notification Center keeps only its latest one.
    /// "Unplugged" warnings are never cleared, and nothing from before the drive's most recent
    /// warning is either, so a drive that keeps dropping out leaves its whole trail.
    private func post(_ content: UNMutableNotificationContent, replacingFor driveID: String? = nil) {
        let center = UNUserNotificationCenter.current()
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        guard let driveID else {
            center.add(request) { _ in }
            return
        }
        center.getDeliveredNotifications { delivered in
            let mine = delivered.filter { $0.request.content.userInfo["drive"] as? String == driveID }
            let lastWarning = mine
                .filter { $0.request.content.userInfo["kind"] as? String == "unsafe" }
                .map(\.date).max() ?? .distantPast
            let stale = mine
                .filter { $0.request.content.userInfo["kind"] as? String != "unsafe" && $0.date > lastWarning }
                .map(\.request.identifier)
            if !stale.isEmpty { center.removeDeliveredNotifications(withIdentifiers: stale) }
            center.add(request) { _ in }
        }
    }

    private func play(_ url: URL) {
        guard let sound = NSSound(contentsOf: url, byReference: true) else { return }
        players.append(sound)
        if players.count > 8 { players.removeFirst() }
        sound.play()
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }

    /// Opens a Finder window with the drive selected. Opening the drive itself would count as
    /// reading it, and macOS would ask for removable-volume access.
    private func showInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// Clicking a "connected" notification shows the drive in Finder.
    /// Other notifications open Disk Alert's settings.
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        defer { completionHandler() }
        if response.actionIdentifier == Self.skipAction {
            DispatchQueue.main.async { self.skipTonight() }
            return
        }
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
        if let path = response.notification.request.content.userInfo["path"] as? String,
           VolumeInfo.isMounted(path) {
            showInFinder(URL(fileURLWithPath: path))
        } else {
            openMainApp()
        }
    }

    private func openMainApp() {
        // The agent lives at Disk Alert.app/Contents/Library/LoginItems/Disk Alert Agent.app
        let main = Bundle.main.bundleURL
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        if main.pathExtension == "app" {
            NSWorkspace.shared.openApplication(at: main, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    // MARK: Overnight

    static let skipAction = "skip-tonight"
    static let warningCategory = "scheduled-eject-warning"

    private func startOvernight() {
        let skip = UNNotificationAction(identifier: Self.skipAction, title: "Skip Tonight", options: [])
        UNUserNotificationCenter.current().setNotificationCategories([
            UNNotificationCategory(identifier: Self.warningCategory, actions: [skip], intentIdentifiers: [], options: [])
        ])
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(settingsChanged),
            name: AppSettings.changedNotice, object: nil, suspensionBehavior: .deliverImmediately)
        // The wake notification catches a scheduled time missed while the Mac slept.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.overnightTick()
        }
        let tick = Double(ProcessInfo.processInfo.environment["DISKALERT_TEST_TICK"] ?? "") ?? 15
        let t = Timer(timeInterval: tick, repeats: true) { [weak self] _ in self?.overnightTick() }
        RunLoop.main.add(t, forMode: .common)
        overnightTimer = t
        // After the first few seconds, once drives already plugged in are known.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { self.settingsChanged() }
    }

    @objc private func settingsChanged() {
        updateKeepAwake()
        let s = Store.settings
        if !(s.enabled && s.scheduledEject) {
            ejectDue = nil; ejectDueMinutes = nil
        } else if ejectDueMinutes != s.scheduledEjectMinutes || ejectDue == nil {
            ejectDueMinutes = s.scheduledEjectMinutes
            ejectDue = Overnight.next(minutes: s.scheduledEjectMinutes, after: Date())
            warned = false; toldPostponed = false
            log("Scheduled eject: next at \(ejectDue!)")
        }
    }

    /// Mounted drives the overnight options cover.
    /// In test mode only disk images count, never a real drive: a test must not keep awake, and
    /// above all must not eject, a drive someone is using.
    private func covered(_ s: AppSettings) -> [Volume] {
        mounted.values
            .filter { !imagesCount || $0.category == .diskImage }
            .filter { Overnight.covers(driveID: $0.id, isDiskImage: $0.category == .diskImage && !imagesCount, chosen: s.overnightDrives) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Holds the Mac awake (the screen can still turn off) while a covered drive is connected.
    /// Closing a MacBook's lid still sleeps it, unless it's on power with a display attached.
    private func updateKeepAwake() {
        updateAwakeAssertion()
        updateLidAwake()
    }

    private func updateAwakeAssertion() {
        let s = Store.settings
        let names = (s.enabled && s.keepAwake) ? covered(s).map(\.name) : []
        guard names != awakeFor else { return }
        if let id = awakeAssertion { IOPMAssertionRelease(id); awakeAssertion = nil }
        awakeFor = names
        guard !names.isEmpty else { return log("Keep awake: off") }
        let reason = "Disk Alert: keeping the Mac awake while \(names.joined(separator: ", ")) \(names.count == 1 ? "is" : "are") connected"
        var id: IOPMAssertionID = 0
        if IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                       IOPMAssertionLevel(kIOPMAssertionLevelOn), reason as CFString, &id) == kIOReturnSuccess {
            awakeAssertion = id
            log("Keep awake: on (\(names.joined(separator: ", ")))")
        } else {
            log("Keep awake: macOS refused")
        }
    }

    /// Seconds since anyone typed, clicked or moved the mouse.
    private var idleFor: TimeInterval {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }

    private func overnightTick() {
        lidTick()
        guard let due = ejectDue, !scheduledRunning else { return }
        let s = Store.settings
        let drives = covered(s)
        switch Overnight.decide(due: due, now: Date(), warned: warned, idleFor: idleFor) {
        case .wait:
            break
        case .warn:
            warned = true
            guard !drives.isEmpty else { break }
            let c = UNMutableNotificationContent()
            c.title = "Ejecting at \(Overnight.clock(minutes: s.scheduledEjectMinutes))"
            c.subtitle = drives.map(\.name).joined(separator: ", ")
            c.body = s.scheduledEjectMode == .quitThenForce
                ? "Apps using it will quit (they’ll ask to save). Save your work, or skip tonight."
                : "Only if nothing is using it. Skip tonight to keep it connected."
            c.categoryIdentifier = Self.warningCategory
            c.userInfo = ["kind": "schedule"]
            log("Notification: \(c.title) | \(c.subtitle) | \(c.body)")
            post(c)
        case .postpone(let later):
            ejectDue = later
            warned = true
            guard !drives.isEmpty, !toldPostponed else { break }
            toldPostponed = true
            let c = UNMutableNotificationContent()
            c.title = "Eject postponed"
            c.subtitle = drives.map(\.name).joined(separator: ", ")
            c.body = "You’re using the Mac, so it waits until you’ve stepped away. It checks again every 15 minutes."
            c.userInfo = ["kind": "schedule"]
            log("Notification: \(c.title) | \(c.subtitle) | \(c.body)")
            post(c)
        case .skipMissed:
            log("Scheduled eject: missed while the Mac was asleep, skipped")
            ejectDue = Overnight.next(minutes: s.scheduledEjectMinutes, after: Date()); warned = false; toldPostponed = false
        case .run:
            ejectDue = Overnight.next(minutes: s.scheduledEjectMinutes, after: Date()); warned = false; toldPostponed = false
            runScheduledEject(drives.map(\.url.path), mode: s.scheduledEjectMode) { _ in }
        }
    }

    private func skipTonight() {
        guard let due = ejectDue else { return }
        let s = Store.settings
        ejectDue = Overnight.next(minutes: s.scheduledEjectMinutes, after: due.addingTimeInterval(60))
        warned = false; toldPostponed = false
        log("Scheduled eject: skipped tonight, next at \(ejectDue!)")
    }

    /// Ejects each drive the scheduled way, in the background, one after another. Reports a line per
    /// drive ("ejected", "forced", "skipped", "failed") for the tests.
    func runScheduledEject(_ paths: [String], mode: ScheduledEjectMode, danger: LidDanger? = nil,
                           done: @escaping ([String]) -> Void) {
        // "Ejected on schedule", or "Ejected so the Mac could sleep (the battery was low)".
        let how = danger.map { "Ejected so the Mac could sleep (\($0.reason))" } ?? "Ejected on schedule"
        let forced = danger.map { "Force ejected so the Mac could sleep (\($0.reason))" } ?? "Force ejected on schedule"
        let notEjected = danger == nil ? "Not ejected on schedule" : "Not ejected"
        guard !paths.isEmpty else { return done([]) }
        scheduledRunning = true
        let grace = Double(ProcessInfo.processInfo.environment["DISKALERT_QUIT_GRACE"] ?? "") ?? 60
        DispatchQueue.global(qos: .userInitiated).async {
            var lines: [String] = []
            for path in paths where VolumeInfo.isMounted(path) {
                let name = (path as NSString).lastPathComponent
                let note = { (text: String) in DispatchQueue.main.sync { self.ejectNote[path] = text } }
                note("\(how). Safe to unplug")
                var line: String
                switch mode {
                case .onlyIfFree:
                    let r = CarefulEject.tryAFewTimes(path, attempts: 3, gap: 2, cancelled: { false })
                    if r.ejected {
                        line = "ejected"
                    } else {
                        let using = CarefulEject.users(path, extra: r.dissenters).map(\.name)
                        line = "skipped | using: \(using.joined(separator: ", "))"
                        self.notifyNotEjected(notEjected, name, "Left connected: \(using.isEmpty ? "something" : EjectWords.list(using)) \(using.count == 1 ? "was" : "were") using it.")
                    }
                case .quitThenForce:
                    let o = CarefulEject.quitAppsAndEject(path, grace: grace, progress: { p in
                        if case .ejecting(let quit) = p, !quit.isEmpty {
                            note("\(how) after quitting \(EjectWords.list(quit)). Safe to unplug")
                        }
                    })
                    if o.ejected {
                        line = "ejected | quit: \(o.quit.joined(separator: ", "))"
                    } else {
                        let holding = o.didntQuit.isEmpty ? o.stillUsing.map(\.name) : o.didntQuit
                        note(forced + (holding.isEmpty ? "" : ": \(EjectWords.list(holding)) wouldn’t let go") + ". Safe to unplug")
                        let why = ForceEject.run(mountPoint: path)
                        if !VolumeInfo.isMounted(path) {
                            line = "forced | quit: \(o.quit.joined(separator: ", ")) | didn't quit: \(o.didntQuit.joined(separator: ", "))"
                        } else {
                            line = "failed | \(why ?? "still mounted")"
                            self.notifyNotEjected(notEjected, name, "Even a force eject didn’t work: \(why ?? "it’s still mounted"). Eject it yourself before unplugging.")
                        }
                    }
                }
                self.log("Scheduled eject: \(name): \(line)")
                lines.append(line)
            }
            DispatchQueue.main.async {
                self.scheduledRunning = false
                // A drive that didn't eject keeps its note from being used by a later, manual eject.
                for path in paths where VolumeInfo.isMounted(path) { self.ejectNote.removeValue(forKey: path) }
                done(lines)
            }
        }
    }

    /// Silent: it's the middle of the night. Waits in Notification Center for the morning.
    private func notifyNotEjected(_ title: String, _ name: String, _ body: String) {
        DispatchQueue.main.async {
            let c = UNMutableNotificationContent()
            c.title = title
            c.subtitle = name
            c.body = body
            c.userInfo = ["kind": "schedule"]
            self.log("Notification: \(c.title) | \(c.subtitle) | \(c.body)")
            self.post(c)
        }
    }

    // MARK: Lid closed

    /// Asks the lid helper to keep the Mac awake with its lid closed while a covered drive is
    /// connected, and stops asking the moment none is (or the setting goes off). The request is
    /// rewritten every tick, so the helper can tell a live agent from a stuck one.
    private func updateLidAwake() {
        let s = Store.settings
        let want = s.enabled && s.keepAwake && s.keepAwakeLidClosed && !covered(s).isEmpty && lidGuard != .done
        let path = LidAwake.requestPath
        if want {
            do {
                try "\(getpid())\n".write(toFile: path, atomically: true, encoding: .utf8)
                if !lidRequested { log("Lid closed: keeping awake (\(covered(s).map(\.name).joined(separator: ", ")))") }
                lidRequested = true; lidRequestFailed = false
            } catch {
                if !lidRequestFailed { log("Lid closed: can't ask the helper (\(path)): is it installed?") }
                lidRequestFailed = true; lidRequested = false
            }
        } else if lidRequested || FileManager.default.fileExists(atPath: path) {
            try? FileManager.default.removeItem(atPath: path)
            if lidRequested { log("Lid closed: normal sleep again") }
            lidRequested = false
        }
    }

    /// Stops asking, for when the agent quits.
    func dropLidRequest() {
        if lidRequested { try? FileManager.default.removeItem(atPath: LidAwake.requestPath) }
        lidRequested = false
    }

    /// Every 15 s: keeps the request fresh, and with the lid closed on a low battery or a hot Mac,
    /// ejects the drives the way the scheduled eject does, then lets the Mac sleep.
    private func lidTick() {
        let danger = Overnight.lidDanger(lidClosed: LidAwake.lidClosed,
                                         batteryOnBattery: LidAwake.batteryPercentOnBattery, hot: LidAwake.hot)
        if lidGuard == .done && danger == nil {
            lidGuard = .idle
            log("Lid closed: safe again (lid open, on power or cooler)")
        }
        if lidGuard == .idle, lidRequested, let danger, !scheduledRunning {
            let s = Store.settings
            let drives = covered(s)
            lidGuard = .running
            log("Lid closed: \(danger.title), ejecting \(drives.map(\.name).joined(separator: ", ")) so the Mac can sleep")
            let c = UNMutableNotificationContent()
            c.title = danger.title
            c.subtitle = drives.map(\.name).joined(separator: ", ")
            c.body = "The lid is closed, so Disk Alert is ejecting \(drives.count == 1 ? "it" : "them") and then letting the Mac sleep. Apps using \(drives.count == 1 ? "it" : "them") will quit."
            c.userInfo = ["kind": "schedule"]
            log("Notification: \(c.title) | \(c.subtitle) | \(c.body)")
            post(c)
            runScheduledEject(drives.map(\.url.path), mode: .quitThenForce, danger: danger) { [weak self] _ in
                guard let self else { return }
                // Even if a drive couldn't be ejected, stop holding the Mac awake: a flat battery or
                // an overheating Mac is worse.
                self.lidGuard = .done
                self.updateLidAwake()
            }
        }
        updateLidAwake()
    }

    /// Written to the agent's log, where the tests read it (launchd discards it otherwise).
    private func log(_ text: String) {
        FileHandle.standardError.write(Data((text + "\n").utf8))
    }

    // MARK: Test

    func sendTest() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in
            DispatchQueue.main.async {
                let s = Store.settings
                let content = UNMutableNotificationContent()
                content.title = s.connectTitle
                content.subtitle = "Test Drive"
                content.body = "This is how alerts will look."
                if let file = Sounds.url(for: s.connectSound) {
                    if s.playSoundDirectly { self.play(file) }
                    else { content.sound = UNNotificationSound(named: UNNotificationSoundName(file.lastPathComponent)) }
                }
                self.post(content)
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { exit(0) }
            }
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let monitor = Monitor()
var signalSources: [DispatchSourceSignal] = []
let args = CommandLine.arguments
if args.contains("--test") {
    monitor.sendTest()
} else if let i = args.firstIndex(of: "--eject-now"), i + 1 < args.count {
    // For the tests: the scheduled eject, right now, on one drive. Prints the outcome and exits.
    monitor.start()
    let mode: ScheduledEjectMode = args.contains("--only-if-free") ? .onlyIfFree : .quitThenForce
    DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
        monitor.runScheduledEject([args[i + 1]], mode: mode) { lines in
            print("Result: " + (lines.first ?? "not mounted"))
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { exit(0) }
        }
    }
} else {
    monitor.start()
}
// Quitting stops the lid request at once (a crash is caught by the helper, which checks the agent runs).
for sig in [SIGTERM, SIGINT, SIGHUP] {
    signal(sig, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    source.setEventHandler { monitor.dropLidRequest(); exit(0) }
    source.resume()
    signalSources.append(source)
}
app.run()
