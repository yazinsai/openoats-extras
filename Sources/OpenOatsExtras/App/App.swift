import AppKit
import ServiceManagement

/// One feature the user can turn on or off. The host follows OpenOats and tells the extras that are on.
@MainActor protocol Extra: AnyObject {
    var id: String { get }           // "screenshots", "call-assistant"; the on/off switch is UserDefaults `extra.<id>`
    var name: String { get }
    var blurb: String { get }        // one sentence for the store card
    var symbol: String { get }       // SF Symbol for the store card
    var color: NSColor { get }       // the store card's icon tile
    var unavailable: String? { get } // why it can't run here, nil when it can
    var steps: [String] { get }      // the welcome tour: how to use it, a short sentence each
    var needs: String { get }        // the welcome tour: what it needs to run
    var status: String { get }       // one line at the top of the menu
    var recording: Bool { get }      // shows the recording icon in the menu bar
    var onChange: (() -> Void)? { get set }  // set by the host; call it when `recording` changes
    func meetingChanged(_ live: URL?)  // every poll while on; nil = no live meeting
    func turnedOff()                   // stop whatever it runs
    func menuItems() -> [NSMenuItem]   // its own section in the menu
    func quit() async                  // finish work before the app quits
}

let defaults = UserDefaults.standard
let openOatsBundleID = "com.openoats.app"
// OPENOATS_EXTRAS_MEETINGS_DIR points the app at a stand-in folder for testing.
let openOatsMeetings = ProcessInfo.processInfo.environment["OPENOATS_EXTRAS_MEETINGS_DIR"].map { URL(fileURLWithPath: $0) }
    ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("OpenOats/Meetings")

func isRecording(_ meeting: URL) -> Bool {
    guard let data = try? Data(contentsOf: meeting.appendingPathComponent("meeting.json")),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
    return json["state"] as? String == "recording"
}

/// The folder of the meeting OpenOats is recording right now, if any. A stand-in folder needs no OpenOats running.
func liveOpenOatsMeeting() -> URL? {
    guard ProcessInfo.processInfo.environment["OPENOATS_EXTRAS_MEETINGS_DIR"] != nil
            || !NSRunningApplication.runningApplications(withBundleIdentifier: openOatsBundleID).isEmpty,
          let newest = (try? FileManager.default.contentsOfDirectory(at: openOatsMeetings, includingPropertiesForKeys: nil))?
              .filter(\.hasDirectoryPath).max(by: { $0.lastPathComponent < $1.lastPathComponent }),
          isRecording(newest) else { return nil }
    return newest
}

@MainActor final class App: NSObject, NSApplicationDelegate, NSMenuDelegate, ObservableObject {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    let extras: [any Extra]
    var store: NSWindow?
    var tour: NSWindow?

    override init() {
        let screenshots = ScreenshotsExtra()
        extras = [screenshots, CallAssistantExtra(screenshots: screenshots), TeleprompterExtra(screenshots: screenshots)]
        super.init()
    }

    func isOn(_ extra: any Extra) -> Bool { extra.unavailable == nil && defaults.bool(forKey: "extra.\(extra.id)") }

    func set(_ extra: any Extra, on: Bool) {
        objectWillChange.send()
        defaults.set(on, forKey: "extra.\(extra.id)")
        if !on { extra.turnedOff() }
        poll()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        // Never shown (menu bar app), but without it Cmd+V and friends do nothing in the brief box and key field.
        let edit = NSMenu(title: "Edit")
        for (title, action, key) in [("Undo", "undo:", "z"), ("Cut", "cut:", "x"), ("Copy", "copy:", "c"), ("Paste", "paste:", "v"), ("Select All", "selectAll:", "a")] {
            edit.addItem(withTitle: title, action: Selector(action), keyEquivalent: key)
        }
        NSApp.mainMenu = NSMenu()
        NSApp.mainMenu!.addItem(withTitle: "Edit", action: nil, keyEquivalent: "").submenu = edit
        for extra in extras { extra.onChange = { [weak self] in self?.refreshIcon() } }
        refreshIcon()
        Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.poll() } }
        Updater.shared.start()
        if !extras.contains(where: isOn) { defaults.bool(forKey: "tour.seen") ? openStore() : openTour() }
    }

    func poll() {
        let live = liveOpenOatsMeeting()
        for extra in extras where isOn(extra) { extra.meetingChanged(live) }
        refreshIcon()
    }

    func refreshIcon() {
        let recording = extras.contains { isOn($0) && $0.recording }
        let image = recording ? NSImage(systemSymbolName: "record.circle.fill", accessibilityDescription: nil)! : logoImage(size: 18)
        image.accessibilityDescription = recording ? "OpenOats Extras, recording" : "OpenOats Extras"
        item.button?.image = image
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let on = extras.filter(isOn)
        if on.isEmpty { menu.addItem(withTitle: "No extras on", action: nil, keyEquivalent: "") }
        for extra in on { menu.addItem(withTitle: extra.status, action: nil, keyEquivalent: "") }
        for extra in on {
            menu.addItem(.separator())
            menu.addItem(.sectionHeader(title: extra.name))
            extra.menuItems().forEach(menu.addItem)
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Browse Extras…", action: #selector(openStore), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Welcome Tour…", action: #selector(openTour), keyEquivalent: "").target = self
        let login = menu.addItem(withTitle: "Open at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(.separator())
        menu.addItem(withTitle: "Check for Updates…", action: #selector(Updater.check), keyEquivalent: "").target = Updater.shared
        menu.addItem(withTitle: "Quit OpenOats Extras", action: #selector(quit), keyEquivalent: "").target = self
    }

    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() } else { try SMAppService.mainApp.register() }
        } catch {
            NSApp.activate(ignoringOtherApps: true)
            NSAlert(error: error).runModal()
        }
    }

    /// Lets each extra finish (screenshots run their cleanup step) before quitting.
    @objc func quit() {
        Task { @MainActor in
            for extra in extras { await extra.quit() }
            NSApp.terminate(nil)
        }
    }
}
