import SwiftUI

/// The Sleep tab: keeping the Mac awake while a drive is connected (even with the lid closed),
/// and ejecting drives at a set time.
struct SleepTab: View {
    @EnvironmentObject var model: AppModel
    @State private var installing = false
    @State private var lidError: String?

    var body: some View {
        Form {
            Section {
                Text("A sleeping Mac powers its USB ports down. When it wakes, often by itself during the night, a drive can drop off and come back, which macOS counts as unplugging it without ejecting. That can damage a drive, especially an exFAT or FAT one.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section {
                Toggle(isOn: $model.settings.keepAwake) {
                    Text("Keep the Mac awake while a drive is connected")
                    Text("The screen still turns off. The Mac can sleep again once the drive is ejected or unplugged.")
                }
                Toggle(isOn: lidBinding) {
                    Text("Even with the lid closed (needs your password once)")
                    Text("If the battery drops below \(Overnight.lowBattery)% or the Mac gets hot while the lid is closed, Disk Alert ejects the drive the same way as the scheduled eject, then lets the Mac sleep.")
                }
                .disabled(!model.settings.keepAwake || installing)
                .padding(.leading, 20)
                if installing {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Waiting for your password…").foregroundStyle(.secondary)
                    }
                    .padding(.leading, 20)
                }
                if let lidError {
                    Text("Couldn’t set it up: \(lidError)")
                        .font(.caption).foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 20)
                }
                if model.settings.keepAwakeLidClosed && LidHelper.needsUpdate && !installing {
                    Button("Update the lid helper (needs your password)") { installHelper() }
                        .padding(.leading, 20)
                }
                if model.settings.keepAwake {
                    LabeledContent("Right now") {
                        HStack(spacing: 6) {
                            if let color = nowDot {
                                Circle().fill(color).frame(width: 8, height: 8)
                            }
                            Text(keepAwakeNow).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
                        }
                    }
                }
            } header: {
                Text("Keep Awake")
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text(model.settings.keepAwakeLidClosed
                         ? "Normal sleep comes back as soon as the drive is ejected or unplugged, or if Disk Alert quits."
                         : "Without it, closing a MacBook’s lid still puts it to sleep, unless it’s on power with an external display connected.")
                    if LidHelper.isInstalled && !model.settings.keepAwakeLidClosed && !installing {
                        Button("Remove the lid helper…") { removeHelper() }
                            .buttonStyle(.link)
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                Toggle(isOn: $model.settings.scheduledEject) {
                    Text("Eject drives every night")
                    Text("Together with Keep awake, the drive is closed safely and then the Mac sleeps as usual.")
                }
                if model.settings.scheduledEject {
                    DatePicker("At", selection: timeBinding, displayedComponents: .hourAndMinute)
                    Picker("When something is using a drive", selection: $model.settings.scheduledEjectMode) {
                        ForEach(ScheduledEjectMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.radioGroup)
                    Text(model.settings.scheduledEjectMode.detail)
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                Text("Scheduled Eject")
            } footer: {
                Text("A notification 5 minutes before lets you skip tonight. If you’re using the Mac at that time, it waits until you step away. If the Mac was asleep at that time, it doesn’t eject later.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                Picker("Drives", selection: allDrivesBinding) {
                    Text("Every drive").tag(true)
                    Text("Only the drives ticked below").tag(false)
                }
                .pickerStyle(.radioGroup)
                if !model.settings.overnightDrives.isEmpty || !allDrivesChosen {
                    if realDrives.isEmpty {
                        Text("Drives show up here after they connect once.").foregroundStyle(.secondary)
                    }
                    ForEach(realDrives) { drive in
                        Toggle(isOn: driveBinding(drive.id)) {
                            Text(drive.name)
                            Text(drive.format.isEmpty ? Format.bytes(drive.capacity) : "\(drive.format) · \(Format.bytes(drive.capacity))")
                        }
                    }
                }
            } header: {
                Text("Which drives")
            } footer: {
                Text("Disk images are never included.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: SettingsLayout.size.width, height: SettingsLayout.size.height)
        .onAppear { model.refresh() }
    }

    private var realDrives: [KnownDrive] { model.drives.filter { $0.category != .diskImage } }

    private var keepAwakeNow: String {
        guard model.settings.enabled else { return "Off while Disk Alert is paused" }
        let names = model.overnightDrivesConnected
        if names.isEmpty { return "Not needed: no drive connected" }
        let lid = model.keepingAwake.lidClosed ? ", even with the lid closed" : ""
        return "Keeping awake for \(EjectWords.list(names))\(lid)"
    }

    /// Blue while keeping awake, green when that includes with the lid closed: the same dots as the
    /// menu bar icon.
    private var nowDot: Color? {
        let k = model.keepingAwake
        guard k.on else { return nil }
        return Color(nsColor: k.lidClosed ? MenuBarIcon.dotGreen : MenuBarIcon.dotBlue)
    }

    private var lidBinding: Binding<Bool> {
        Binding(get: { model.settings.keepAwakeLidClosed && LidHelper.isInstalled },
                set: { on in
                    lidError = nil
                    if on && (!LidHelper.isInstalled || LidHelper.needsUpdate) {
                        installHelper()
                    } else {
                        model.settings.keepAwakeLidClosed = on
                    }
                })
    }

    private func installHelper() {
        installing = true
        LidHelper.install { error in
            installing = false
            if let error {
                if !error.isEmpty { lidError = error }   // empty: the password dialog was cancelled
            } else {
                model.settings.keepAwakeLidClosed = true
            }
        }
    }

    private func removeHelper() {
        installing = true
        LidHelper.uninstall { error in
            installing = false
            if let error, !error.isEmpty { lidError = error }
            model.refresh()
        }
    }

    /// "Only the drives ticked below" with none ticked would mean every drive, so the choice is kept
    /// separately until a drive is ticked.
    @State private var onlyChosen = false
    private var allDrivesChosen: Bool { model.settings.overnightDrives.isEmpty && !onlyChosen }

    private var allDrivesBinding: Binding<Bool> {
        Binding(get: { allDrivesChosen },
                set: { all in
                    onlyChosen = !all
                    if all { model.settings.overnightDrives = [] }
                })
    }

    private func driveBinding(_ id: String) -> Binding<Bool> {
        Binding(get: { model.settings.overnightDrives.contains(id) },
                set: { on in
                    var list = model.settings.overnightDrives.filter { $0 != id }
                    if on { list.append(id) }
                    model.settings.overnightDrives = list
                    onlyChosen = true
                })
    }

    private var timeBinding: Binding<Date> {
        Binding(
            get: {
                let m = model.settings.scheduledEjectMinutes
                return Calendar.current.date(bySettingHour: m / 60, minute: m % 60, second: 0, of: Date()) ?? Date()
            },
            set: { date in
                let c = Calendar.current.dateComponents([.hour, .minute], from: date)
                model.settings.scheduledEjectMinutes = (c.hour ?? 0) * 60 + (c.minute ?? 0)
            })
    }
}
