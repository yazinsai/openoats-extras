import AppKit
import ServiceManagement

let defaults = UserDefaults.standard
let openOatsBundleID = "com.openoats.app"
// MEETINGSHOTS_MEETINGS_DIR points the app at a stand-in folder for testing.
let openOatsMeetings = ProcessInfo.processInfo.environment["MEETINGSHOTS_MEETINGS_DIR"].map { URL(fileURLWithPath: $0) }
    ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("OpenOats/Meetings")

/// The folder of the meeting OpenOats is recording right now, if any. A stand-in folder needs no OpenOats running.
func liveOpenOatsMeeting() -> URL? {
    guard ProcessInfo.processInfo.environment["MEETINGSHOTS_MEETINGS_DIR"] != nil
            || !NSRunningApplication.runningApplications(withBundleIdentifier: openOatsBundleID).isEmpty,
          let newest = (try? FileManager.default.contentsOfDirectory(at: openOatsMeetings, includingPropertiesForKeys: nil))?
              .filter(\.hasDirectoryPath).max(by: { $0.lastPathComponent < $1.lastPathComponent }),
          isRecording(newest) else { return nil }
    return newest
}

/// Marked as a directory up front: otherwise the URL changes once the folder exists and no longer compares equal.
func shotsDir(in meeting: URL) -> URL { meeting.appendingPathComponent("screenshots", isDirectory: true) }

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    let picker = RegionPicker()
    var session: Session?
    var busy = false
    var note = ""                 // last outcome, shown at the top of the menu
    var declined: String?         // path of a live meeting the user stopped by hand, so we do not restart it

    var region: Region? {
        get { defaults.data(forKey: "region").flatMap { try? JSONDecoder().decode(Region.self, from: $0) } }
        set { defaults.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: "region") }
    }
    var follow: Bool {
        get { defaults.object(forKey: "follow") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "follow") }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        refreshIcon()
        if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
        Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in self?.followOpenOats() }
    }

    func followOpenOats() {
        guard follow, !busy else { return }
        let live = liveOpenOatsMeeting()
        if live?.path != declined { declined = nil }
        let target = live.map(shotsDir)
        if let s = session {
            if s.auto, s.dir.path != target?.path { stop() }
        } else if let target, declined == nil {
            start(dir: target, auto: true)
        }
    }

    func start(dir: URL, auto: Bool) {
        guard session == nil, !busy else { return }
        guard CGPreflightScreenCaptureAccess() else {
            note = "Needs Screen Recording permission (System Settings → Privacy & Security)"
            CGRequestScreenCaptureAccess()
            return
        }
        busy = true
        let s = Session(dir: dir, auto: auto)
        s.onStreamDied = { [weak self] in if self?.session === s { self?.stop() } }
        Task { @MainActor in
            do {
                try await s.start(region: self.region)
                self.session = s
                defaults.set(dir.path, forKey: "lastDir")
                self.note = ""
            } catch {
                self.note = "Could not start: \(error.localizedDescription)"
            }
            self.busy = false
            self.refreshIcon()
        }
    }

    func stop() {
        guard let s = session, !busy else { return }
        busy = true
        session = nil
        refreshIcon()
        Task { @MainActor in
            let result = await s.stop()
            self.note = "Last meeting: \(result.kept) screenshots, \(result.dropped) duplicates removed"
            self.busy = false
        }
    }

    func refreshIcon() {
        let name = session == nil ? "camera.viewfinder" : "record.circle.fill"
        item.button?.image = NSImage(systemSymbolName: name, accessibilityDescription: "MeetingShots")
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector?, on: Bool = false) {
            let i = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            i.target = self
            i.state = on ? .on : .off
        }
        if let s = session {
            add("Capturing: \(s.count) screenshots so far", nil)
        } else {
            add(busy ? "Cleaning up…" : (note.isEmpty ? "Idle" : note), nil)
        }
        menu.addItem(.separator())
        add(session == nil ? "Start Capturing" : "Stop Capturing", #selector(toggle))
        let area = region.map { " (\(Int($0.rect.width))×\(Int($0.rect.height)))" } ?? " (whole screen)"
        add("Set Capture Area…" + area, #selector(setArea))
        add("Open Last Screenshots", defaults.string(forKey: "lastDir") == nil ? nil : #selector(openLast))
        menu.addItem(.separator())
        add("Start and Stop with OpenOats", #selector(toggleFollow), on: follow)
        add("Open at Login", #selector(toggleLogin), on: SMAppService.mainApp.status == .enabled)
        menu.addItem(.separator())
        add("Quit MeetingShots", #selector(quit))
    }

    @objc func toggle() {
        if let s = session {
            if s.auto { declined = s.dir.deletingLastPathComponent().path }
            stop()
        } else {
            let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("MeetingShots/\(shotNameFormat.string(from: Date()))")
            start(dir: liveOpenOatsMeeting().map(shotsDir) ?? dir, auto: false)
        }
    }

    @objc func setArea() {
        picker.pick { [weak self] picked in
            guard let self, let picked else { return }
            self.region = picked
            if let s = self.session { Task { await s.update(region: picked) } }
        }
    }

    @objc func openLast() {
        if let path = defaults.string(forKey: "lastDir") { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
    }

    @objc func toggleFollow() { follow.toggle() }

    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() } else { try SMAppService.mainApp.register() }
        } catch {
            note = "Could not change Open at Login: \(error.localizedDescription)"
        }
    }

    /// Finish the cleanup step before quitting so a meeting is never left half-processed.
    @objc func quit() {
        guard let s = session else { return NSApp.terminate(nil) }
        session = nil
        Task { @MainActor in
            _ = await s.stop()
            NSApp.terminate(nil)
        }
    }
}

// MARK: - Entry point

let args = CommandLine.arguments
func value(after flag: String, offset: Int = 1) -> String? {
    args.firstIndex(of: flag).flatMap { $0 + offset < args.count ? args[$0 + offset] : nil }
}
if args.contains("--selftest") {
    assistantSelfTest()
    selfTest()
} else if let dir = value(after: "--assist") {
    guard #available(macOS 26, *) else { print("the Call Assistant needs macOS 26"); exit(1) }
    Task { await assistHeadless(meeting: URL(fileURLWithPath: dir), briefFile: value(after: "--brief").map { URL(fileURLWithPath: $0) }) }
    RunLoop.main.run()
} else if let brief = value(after: "--cards"), let transcript = value(after: "--cards", offset: 2) {
    Task { await cardsOnce(brief: URL(fileURLWithPath: brief), transcript: URL(fileURLWithPath: transcript), cards: value(after: "--cards", offset: 3).map { URL(fileURLWithPath: $0) }) }
    RunLoop.main.run()
} else if let i = args.firstIndex(of: "--process"), i + 1 < args.count {
    let result = process(URL(fileURLWithPath: args[i + 1]))
    print("\(result.kept) kept, \(result.dropped) removed")
} else if let i = args.firstIndex(of: "--capture"), i + 2 < args.count, let seconds = Double(args[i + 2]) {
    // Headless run for testing: MeetingShots --capture <dir> <seconds> [x y w h]
    let nums = args.dropFirst(i + 3).compactMap(Double.init)
    let region = nums.count == 4 ? Region(displayID: CGMainDisplayID(), rect: CGRect(x: nums[0], y: nums[1], width: nums[2], height: nums[3])) : nil
    let session = Session(dir: URL(fileURLWithPath: args[i + 1]), auto: false)
    Task {
        do {
            try await session.start(region: region)
            try await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
            let result = await session.stop()
            print("\(result.kept) kept, \(result.dropped) removed")
            exit(0)
        } catch {
            print("capture failed: \(error)")
            exit(1)
        }
    }
    RunLoop.main.run()
} else {
    let app = NSApplication.shared
    let delegate = App()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
