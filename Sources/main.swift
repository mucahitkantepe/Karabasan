import Cocoa
import IOKit
import IOKit.ps
import IOKit.pwr_mgt
import ServiceManagement
import UserNotifications

// MARK: - Settings

enum Key {
    static let lowPowerOnBattery = "lowPowerOnBattery"
    static let screenOffWhenLidClosed = "screenOffWhenLidClosed"
    static let keepScreenAwake = "keepScreenAwakeWhileOpen"
    static let safetyStopPercent = "safetyStopPercent"
    // Set only while Karabasan has changed something it must put back, so it survives crashes and restarts.
    static let savedLowPower = "restore.batteryLowPowerMode"
    static let savedBrightness = "restore.builtinBrightness"
}

let defaults = UserDefaults.standard

struct Duration {
    let title: String
    let seconds: TimeInterval? // nil = until turned off
}

let durations: [Duration] = [
    Duration(title: "30 Minutes", seconds: 30 * 60),
    Duration(title: "1 Hour", seconds: 60 * 60),
    Duration(title: "2 Hours", seconds: 2 * 60 * 60),
    Duration(title: "4 Hours", seconds: 4 * 60 * 60),
    Duration(title: "8 Hours", seconds: 8 * 60 * 60),
    Duration(title: "Until Turned Off", seconds: nil),
]
let indefiniteIndex = durations.count - 1
let safetyStopChoices = [0, 5, 10, 20]

/// Commands the sudoers rule allows without a password.
let sudoCommands = [
    "/usr/bin/pmset -a disablesleep 0",
    "/usr/bin/pmset -a disablesleep 1",
    "/usr/bin/pmset -b lowpowermode 0",
    "/usr/bin/pmset -b lowpowermode 1",
]

// MARK: - Shell

@discardableResult
func run(_ path: String, _ args: [String], capture: Bool = false) -> (status: Int32, out: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = capture ? pipe : FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return (-1, "") }
    let data = capture ? pipe.fileHandleForReading.readDataToEndOfFile() : Data()
    p.waitUntilExit()
    return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
}

func sudoPmset(_ args: [String]) -> Bool {
    run("/usr/bin/sudo", ["-n", "/usr/bin/pmset"] + args).status == 0
}

/// True when sudo would run the command without a password (asks nothing, changes nothing).
func sudoAllows(_ command: String) -> Bool {
    run("/usr/bin/sudo", ["-n", "-l"] + command.split(separator: " ").map(String.init)).status == 0
}

// MARK: - System probes

enum System {
    static let rootDomain: io_service_t = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))

    static func lidClosed() -> Bool {
        guard rootDomain != 0,
              let v = IORegistryEntryCreateCFProperty(rootDomain, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? Bool else { return false }
        return v
    }

    static func hasLid() -> Bool {
        guard rootDomain != 0 else { return false }
        return IORegistryEntryCreateCFProperty(rootDomain, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0) != nil
    }

    static func onlineDisplays() -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var n: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &ids, &n) == .success else { return [] }
        return Array(ids.prefix(Int(n)))
    }

    static func hasExternalDisplay() -> Bool { onlineDisplays().contains { CGDisplayIsBuiltin($0) == 0 } }
    static func builtinDisplay() -> CGDirectDisplayID? { onlineDisplays().first { CGDisplayIsBuiltin($0) != 0 } }

    struct Power {
        var onBattery = false
        var percent: Int?
        var charging = false
    }

    static func power() -> Power {
        var result = Power()
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return result }
        if let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() {
            result.onBattery = (type as String) == kIOPSBatteryPowerValue
        }
        guard let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return result }
        for ps in list {
            guard let desc = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any],
                  desc[kIOPSTypeKey] as? String == kIOPSInternalBatteryType else { continue }
            if let cur = desc[kIOPSCurrentCapacityKey] as? Int, let max = desc[kIOPSMaxCapacityKey] as? Int, max > 0 {
                result.percent = cur * 100 / max
            }
            result.charging = desc[kIOPSIsChargingKey] as? Bool ?? false
        }
        return result
    }

    static func sleepDisabled() -> Bool {
        run("/usr/bin/pmset", ["-g"], capture: true).out
            .range(of: #"SleepDisabled\s+1"#, options: .regularExpression) != nil
    }

    /// The Low Power Mode setting of the battery profile (pmset -b), nil on Macs without one.
    static func batteryLowPowerSetting() -> Int? {
        var inBattery = false
        for line in run("/usr/bin/pmset", ["-g", "custom"], capture: true).out.split(separator: "\n") {
            if !line.hasPrefix(" ") { inBattery = line.hasPrefix("Battery Power"); continue }
            guard inBattery else { continue }
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            if parts.count == 2, parts[0] == "lowpowermode" { return Int(parts[1]) }
        }
        return nil
    }
}

// MARK: - Built-in display brightness (DisplayServices, private but stable since 10.12)

enum Brightness {
    typealias GetFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    typealias SetFn = @convention(c) (CGDirectDisplayID, Float) -> Int32
    static let handle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)
    static let getFn: GetFn? = handle.flatMap { dlsym($0, "DisplayServicesGetBrightness") }.map { unsafeBitCast($0, to: GetFn.self) }
    static let setFn: SetFn? = handle.flatMap { dlsym($0, "DisplayServicesSetBrightness") }.map { unsafeBitCast($0, to: SetFn.self) }

    static func get(_ id: CGDirectDisplayID) -> Float? {
        var v: Float = 0
        guard let f = getFn, f(id, &v) == 0 else { return nil }
        return v
    }

    @discardableResult
    static func set(_ id: CGDirectDisplayID, _ v: Float) -> Bool {
        guard let f = setFn else { return false }
        return f(id, v) == 0
    }
}

// MARK: - App

final class KarabasanApp: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var isOn = false
    private var expiresAt: Date?
    private var activeDurationIndex: Int?
    private var assertionID: IOPMAssertionID = 0
    private var expiryTimer: Timer?
    private var tickTimer: Timer?
    private var pollTimer: Timer?
    private var refreshWork: DispatchWorkItem?
    private var expiryPID: Int32?
    private var sudoFailureReported = false
    private var screenOffForLid = false
    private var safetyArmed = true
    private var permissionsOK = true
    private var notifyPort: IONotificationPortRef?
    private var lidNotification: io_object_t = 0
    private var powerSource: CFRunLoopSource?

    private var stateFile: String { NSHomeDirectory() + "/.karabasan_state" }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let me = ProcessInfo.processInfo.processIdentifier
        if NSRunningApplication.runningApplications(withBundleIdentifier: "com.mucahit.karabasan")
            .contains(where: { $0.processIdentifier != me }) {
            NSApp.terminate(nil)
            return
        }

        defaults.register(defaults: [
            Key.lowPowerOnBattery: true,
            Key.screenOffWhenLidClosed: true,
            Key.keepScreenAwake: true,
            Key.safetyStopPercent: 10,
        ])

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(onClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        checkPermissions()
        watchSystemEvents()
        syncWithSystem()

        pollTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            self?.syncWithSystem()
        }
        pollTimer?.tolerance = 5
    }

    // MARK: Events

    private func watchSystemEvents() {
        let ctx = Unmanaged.passUnretained(self).toOpaque()

        // Lid open/close: IOPMrootDomain sends kIOPMMessageClamshellStateChange to general-interest clients
        if System.rootDomain != 0, let port = IONotificationPortCreate(kIOMainPortDefault) {
            notifyPort = port
            IONotificationPortSetDispatchQueue(port, .main)
            IOServiceAddInterestNotification(port, System.rootDomain, kIOGeneralInterest, { refcon, _, _, _ in
                guard let refcon else { return }
                Unmanaged<KarabasanApp>.fromOpaque(refcon).takeUnretainedValue().scheduleRefresh()
            }, ctx, &lidNotification)
        }

        // Charger plugged / unplugged, battery level changes
        if let src = IOPSNotificationCreateRunLoopSource({ refcon in
            guard let refcon else { return }
            Unmanaged<KarabasanApp>.fromOpaque(refcon).takeUnretainedValue().scheduleRefresh()
        }, ctx)?.takeRetainedValue() {
            powerSource = src
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .defaultMode)
        }

        let nc = NotificationCenter.default
        nc.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in self?.scheduleRefresh() }
        nc.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in self?.scheduleRefresh() }
        nc.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in self?.scheduleRefresh() }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in self?.syncWithSystem() }
    }

    /// Coalesces bursts of events (a lid close changes the lid, the displays and the power state at once).
    func scheduleRefresh() {
        refreshWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.refresh() }
        refreshWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    // MARK: Sync with pmset

    private func syncWithSystem() {
        let disabled = System.sleepDisabled()
        let saved = loadState()

        // SleepDisabled survives restarts, the background timer process doesn't: end expired sessions here too.
        if disabled, let expiry = saved, expiry != .distantPast, expiry <= Date() {
            if turnOff() { return }
        }

        if disabled && !isOn {
            // A session we didn't start in this run (relaunch, restart, OS update, Terminal)
            isOn = true
            if let expiry = saved, expiry != .distantPast {
                expiresAt = expiry
                activeDurationIndex = nil
                scheduleExpiry(at: expiry)
            } else {
                expiresAt = nil
                activeDurationIndex = indefiniteIndex
            }
            armSafety()
            applyLowPower()
        } else if !disabled && isOn {
            // The background timer ended it, or something external did
            expiryPID = nil
            sessionEnded()
            return
        } else if !disabled {
            restoreLowPower() // leftovers from a crash or a session that ended while we weren't running
        }
        refresh()
    }

    // MARK: Policy

    /// Applies every rule for the current lid, display and power state. Cheap; called on every event.
    private func refresh() {
        let lidClosed = System.lidClosed()
        let external = System.hasExternalDisplay()
        let power = System.power()
        let inBag = isOn && lidClosed && !external

        // Safety stop: battery hits the floor, or the Mac overheats with the lid shut
        let floor = defaults.integer(forKey: Key.safetyStopPercent)
        if !power.onBattery || (power.percent ?? 100) > floor { safetyArmed = true }
        if isOn, floor > 0 {
            if safetyArmed, power.onBattery, let p = power.percent, p <= floor {
                safetyStop(reason: "Battery is at \(p)%.", sleepNow: lidClosed && !external)
                return
            }
            if inBag, ProcessInfo.processInfo.thermalState == .critical {
                safetyStop(reason: "Your Mac got too hot with the lid closed.", sleepNow: true)
                return
            }
        }

        // Lid closed with no external display: it's in a bag, so the screen goes dark
        let darkScreen = inBag && defaults.bool(forKey: Key.screenOffWhenLidClosed)
        if darkScreen {
            if !screenOffForLid {
                screenOffForLid = true
                dimBuiltinDisplay()
                releaseDisplayAssertion()
                run("/usr/bin/pmset", ["displaysleepnow"])
            }
        } else {
            screenOffForLid = false
            if !lidClosed { restoreBrightness() }
        }

        if isOn && defaults.bool(forKey: Key.keepScreenAwake) && !darkScreen {
            createDisplayAssertion()
        } else {
            releaseDisplayAssertion()
        }

        updateIcon(lidClosed: lidClosed, external: external, power: power)
    }

    private func safetyStop(reason: String, sleepNow: Bool) {
        guard turnOff() else { return }
        notify(title: "Karabasan turned off", body: reason + " Your Mac can sleep again.")
        if sleepNow { run("/usr/bin/pmset", ["sleepnow"]) }
    }

    private func armSafety() {
        // Turning it on below the floor is a deliberate choice: don't stop it again right away.
        let p = System.power()
        safetyArmed = !(p.onBattery && (p.percent ?? 100) <= defaults.integer(forKey: Key.safetyStopPercent))
    }

    // MARK: Brightness

    private func dimBuiltinDisplay() {
        guard defaults.object(forKey: Key.savedBrightness) == nil,
              let id = System.builtinDisplay(), let level = Brightness.get(id), level > 0.01 else { return }
        defaults.set(level, forKey: Key.savedBrightness)
        Brightness.set(id, 0)
    }

    private func restoreBrightness() {
        guard let level = defaults.object(forKey: Key.savedBrightness) as? Float,
              let id = System.builtinDisplay(), Brightness.set(id, level) else { return }
        defaults.removeObject(forKey: Key.savedBrightness)
    }

    // MARK: Low Power Mode (battery profile, so macOS itself switches it on unplug and off on charger)

    private func applyLowPower() {
        guard isOn, defaults.bool(forKey: Key.lowPowerOnBattery) else { restoreLowPower(); return }
        guard defaults.object(forKey: Key.savedLowPower) == nil,
              let current = System.batteryLowPowerSetting(), current == 0 else { return }
        if sudoPmset(["-b", "lowpowermode", "1"]) {
            defaults.set(current, forKey: Key.savedLowPower)
        } else {
            // Usually a sudoers rule from an older version, which only allowed disablesleep.
            permissionsOK = false
            reportSudoFailure(lowPower: true)
        }
    }

    private func restoreLowPower() {
        guard let original = defaults.object(forKey: Key.savedLowPower) as? Int else { return }
        if sudoPmset(["-b", "lowpowermode", String(original)]) {
            defaults.removeObject(forKey: Key.savedLowPower)
        }
    }

    // MARK: Turning on and off

    private func turnOn(_ index: Int) {
        if !isOn {
            guard setSleepDisabled(true) else { return }
        }
        endSessionTimer()
        isOn = true
        activeDurationIndex = index
        if let seconds = durations[index].seconds {
            let expiry = Date().addingTimeInterval(seconds)
            expiresAt = expiry
            saveState(expiry)
            scheduleExpiry(at: expiry)
        } else {
            expiresAt = nil
            saveState(nil)
        }
        armSafety()
        applyLowPower()
        refresh()
    }

    /// Returns false, leaving the session on, if sleep couldn't be re-enabled.
    @discardableResult
    private func turnOff() -> Bool {
        guard setSleepDisabled(false) else { return false }
        sessionEnded()
        return true
    }

    /// Sleep is already allowed again: undo everything the session changed.
    private func sessionEnded() {
        endSessionTimer()
        clearState()
        isOn = false
        expiresAt = nil
        activeDurationIndex = nil
        restoreLowPower()
        refresh()
    }

    // MARK: Timers

    /// Ends the session at expiry: the background process does it even if Karabasan quits,
    /// and syncWithSystem() does it if that process is gone (restart, OS update, logout).
    private func scheduleExpiry(at expiry: Date) {
        endSessionTimer()
        let secs = max(0, Int(expiry.timeIntervalSinceNow.rounded(.up)))
        var command = "sleep \(secs) && /usr/bin/sudo -n /usr/bin/pmset -a disablesleep 0"
        if let original = defaults.object(forKey: Key.savedLowPower) as? Int {
            command += "; /usr/bin/sudo -n /usr/bin/pmset -b lowpowermode \(original)"
        }
        let bg = Process()
        bg.executableURL = URL(fileURLWithPath: "/bin/sh")
        bg.arguments = ["-c", command]
        bg.standardOutput = FileHandle.nullDevice
        bg.standardError = FileHandle.nullDevice
        try? bg.run()
        expiryPID = bg.processIdentifier

        expiryTimer = Timer.scheduledTimer(withTimeInterval: TimeInterval(secs) + 1, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.syncWithSystem()
            if !self.isOn { self.notify(title: "Karabasan turned off", body: "The session ended. Your Mac can sleep again.") }
        }
        tickTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in self?.refresh() }
        tickTimer?.tolerance = 10
    }

    private func endSessionTimer() {
        if let pid = expiryPID {
            kill(pid, SIGTERM)
            expiryPID = nil
        }
        expiryTimer?.invalidate()
        expiryTimer = nil
        tickTimer?.invalidate()
        tickTimer = nil
    }

    // MARK: Icon

    private func updateIcon(lidClosed: Bool, external: Bool, power: System.Power) {
        guard let button = statusItem?.button else { return }
        let tip = isOn ? "Karabasan is on — \(remainingText())" : "Karabasan is off — your Mac sleeps normally"
        let image = NSImage(systemSymbolName: isOn ? "eye.fill" : "eye.slash", accessibilityDescription: tip)
        if isOn, let image {
            let config = NSImage.SymbolConfiguration(paletteColors: [.systemRed])
            let tinted = image.withSymbolConfiguration(config) ?? image
            tinted.isTemplate = false
            button.image = tinted
        } else {
            image?.isTemplate = true
            button.image = image
        }
        button.toolTip = tip
    }

    private func remainingText() -> String {
        guard let expires = expiresAt else { return "until you turn it off" }
        let s = max(0, Int(expires.timeIntervalSinceNow))
        let h = s / 3600, m = (s % 3600) / 60
        let left = h > 0 ? "\(h)h \(m)m left" : "\(max(m, 1))m left"
        let f = DateFormatter()
        f.timeStyle = .short
        return "\(left), until \(f.string(from: expires))"
    }

    // MARK: Click handling

    @objc private func onClick(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else { return }
        if event.type == .rightMouseUp || event.modifierFlags.contains(.control) || event.modifierFlags.contains(.option) {
            showMenu()
        } else if isOn {
            turnOff()
        } else {
            turnOn(indefiniteIndex)
        }
    }

    // MARK: Menu

    private func showMenu() {
        checkPermissions()
        let lidClosed = System.lidClosed()
        let external = System.hasExternalDisplay()
        let power = System.power()
        let menu = NSMenu()
        menu.autoenablesItems = false

        // Status
        menu.addItem(infoItem(isOn ? "Karabasan is On" : "Karabasan is Off", bold: true))
        menu.addItem(infoItem(isOn ? "Sleep blocked, \(remainingText())" : "Your Mac sleeps normally"))
        menu.addItem(infoItem(powerText(power), symbol: powerSymbol(power)))
        if isOn && lidClosed {
            menu.addItem(infoItem(external ? "Lid closed, using external display" : "Lid closed, screen off to save energy",
                                  symbol: external ? "display" : "laptopcomputer"))
        }
        if !permissionsOK {
            menu.addItem(infoItem("Missing permission to change sleep settings", symbol: "exclamationmark.triangle.fill"))
        }

        menu.addItem(.separator())

        let toggle = actionItem(isOn ? "Turn Off" : "Turn On", #selector(toggleFromMenu), symbol: isOn ? "eye.slash" : "eye")
        menu.addItem(toggle)

        let forItem = NSMenuItem(title: isOn ? "Change Duration" : "Turn On For", action: nil, keyEquivalent: "")
        forItem.image = NSImage(systemSymbolName: "timer", accessibilityDescription: nil)
        let sub = NSMenu()
        for (i, d) in durations.enumerated() {
            if i == indefiniteIndex { sub.addItem(.separator()) }
            let item = actionItem(d.title, #selector(durationSelected(_:)))
            item.tag = i
            item.state = isOn && activeDurationIndex == i ? .on : .off
            sub.addItem(item)
        }
        forItem.submenu = sub
        menu.addItem(forItem)

        menu.addItem(.separator())
        menu.addItem(header("While On"))

        let low = actionItem("Low Power Mode on Battery", #selector(toggleSetting(_:)))
        low.representedObject = Key.lowPowerOnBattery
        low.state = defaults.bool(forKey: Key.lowPowerOnBattery) ? .on : .off
        low.toolTip = "Unplugged, your Mac runs in Low Power Mode. Back on the charger, it runs at full speed."
        menu.addItem(low)

        if System.hasLid() {
            let dark = actionItem("Screen Off When Lid Closes", #selector(toggleSetting(_:)))
            dark.representedObject = Key.screenOffWhenLidClosed
            dark.state = defaults.bool(forKey: Key.screenOffWhenLidClosed) ? .on : .off
            dark.toolTip = "Lid closed with no external display (in your bag): the screen sleeps and its brightness drops to zero, restored when you open it."
            menu.addItem(dark)
        }

        let awake = actionItem("Keep Screen Awake", #selector(toggleSetting(_:)))
        awake.representedObject = Key.keepScreenAwake
        awake.state = defaults.bool(forKey: Key.keepScreenAwake) ? .on : .off
        awake.toolTip = "While the lid is open or an external display is in use, the screen doesn't dim or sleep."
        menu.addItem(awake)

        let safety = NSMenuItem(title: "Safety Stop", action: nil, keyEquivalent: "")
        let safetySub = NSMenu()
        safetySub.autoenablesItems = false
        let current = defaults.integer(forKey: Key.safetyStopPercent)
        for pct in safetyStopChoices {
            let item = actionItem(pct == 0 ? "Never" : "At \(pct)% Battery", #selector(safetySelected(_:)))
            item.tag = pct
            item.state = pct == current ? .on : .off
            safetySub.addItem(item)
        }
        safetySub.addItem(.separator())
        safetySub.addItem(infoItem("Also stops if your Mac overheats in a bag"))
        safety.submenu = safetySub
        menu.addItem(safety)

        menu.addItem(.separator())

        let login = actionItem("Open at Login", #selector(toggleLaunchAtLogin))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        if !permissionsOK {
            menu.addItem(actionItem("Grant Permission…", #selector(grantPermissions), symbol: "lock.open"))
        }
        menu.addItem(actionItem("About Karabasan", #selector(showInfo)))
        let quit = actionItem("Quit Karabasan", #selector(NSApplication.terminate(_:)))
        quit.target = NSApp
        quit.keyEquivalent = "q"
        menu.addItem(quit)

        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    private func powerText(_ p: System.Power) -> String {
        guard let pct = p.percent else { return "On power adapter" }
        if p.onBattery {
            return ProcessInfo.processInfo.isLowPowerModeEnabled ? "Battery \(pct)%, Low Power Mode" : "Battery \(pct)%"
        }
        return p.charging ? "Charging, \(pct)%" : "On power adapter, \(pct)%"
    }

    private func powerSymbol(_ p: System.Power) -> String {
        guard let pct = p.percent else { return "powerplug" }
        if !p.onBattery { return "battery.100percent.bolt" }
        switch pct {
        case ..<13: return "battery.0percent"
        case ..<38: return "battery.25percent"
        case ..<63: return "battery.50percent"
        case ..<88: return "battery.75percent"
        default: return "battery.100percent"
        }
    }

    private func infoItem(_ text: String, bold: Bool = false, symbol: String? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
        item.isEnabled = false
        item.attributedTitle = NSAttributedString(string: text, attributes: [
            .font: bold ? NSFont.boldSystemFont(ofSize: 13) : NSFont.menuFont(ofSize: 12),
            .foregroundColor: bold ? NSColor.labelColor : NSColor.secondaryLabelColor,
        ])
        if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        return item
    }

    private func header(_ text: String) -> NSMenuItem {
        if #available(macOS 14.0, *) { return NSMenuItem.sectionHeader(title: text) }
        return infoItem(text)
    }

    private func actionItem(_ title: String, _ action: Selector, symbol: String? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        return item
    }

    @objc private func toggleFromMenu() {
        if isOn { turnOff() } else { turnOn(indefiniteIndex) }
    }

    @objc private func durationSelected(_ sender: NSMenuItem) {
        turnOn(sender.tag)
    }

    @objc private func toggleSetting(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        defaults.set(!defaults.bool(forKey: key), forKey: key)
        if key == Key.lowPowerOnBattery { applyLowPower() }
        screenOffForLid = false // re-evaluate the lid rule from scratch
        refresh()
    }

    @objc private func safetySelected(_ sender: NSMenuItem) {
        defaults.set(sender.tag, forKey: Key.safetyStopPercent)
        armSafety()
        refresh()
    }

    @objc private func toggleLaunchAtLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled { try service.unregister() } else { try service.register() }
        } catch {
            alert("Couldn't change Open at Login", error.localizedDescription + "\n\nYou can add Karabasan in System Settings › General › Login Items.")
        }
    }

    // MARK: Permissions

    private func checkPermissions() {
        permissionsOK = sudoCommands.allSatisfy(sudoAllows)
    }

    /// Writes /etc/sudoers.d/karabasan with one admin prompt. The root shell writes the rule itself,
    /// validates it with visudo and only then moves it in place, so a bad rule can't break sudo.
    @objc private func grantPermissions() {
        let user = NSUserName()
        guard user.range(of: #"^[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil else {
            alert("Can't set up permission", "Unexpected user name: \(user)")
            return
        }
        let rule = "\(user) ALL=(root) NOPASSWD: " + sudoCommands.joined(separator: ", ")
        let tmp = "/etc/sudoers.d/.karabasan.tmp"
        let shell = "printf '%s\\\\n' '\(rule)' > \(tmp) && /usr/sbin/visudo -cf \(tmp) && /bin/chmod 0440 \(tmp) && /bin/mv \(tmp) /etc/sudoers.d/karabasan || { /bin/rm -f \(tmp); exit 1; }"
        let script = "do shell script \"\(shell)\" with prompt \"Karabasan wants to turn sleep and Low Power Mode on and off without asking for your password each time.\" with administrator privileges"
        var error: NSDictionary?
        NSAppleScript(source: script)?.executeAndReturnError(&error)
        checkPermissions()
        sudoFailureReported = false
        if permissionsOK {
            if isOn { applyLowPower() }
            refresh()
        } else if let error, (error[NSAppleScript.errorNumber] as? Int) != -128 {
            alert("Couldn't set up permission", (error[NSAppleScript.errorMessage] as? String) ?? "Unknown error")
        }
    }

    // MARK: About

    @objc private func showInfo() {
        alert("Karabasan", """
        Click the eye to keep your Mac awake until you turn it off. Click again to let it sleep. Right-click (or Control-click) for durations and settings.

        While on, Karabasan blocks all sleep, lid close included, and:
        • on battery, switches to Low Power Mode
        • with the lid closed and no external display (in a bag), turns the screen off and its brightness to zero, and restores it when you open the lid
        • with the lid closed on an external display, keeps working as a desktop
        • turns itself off at the Safety Stop battery level, or if the Mac overheats in a bag, so it can sleep

        Red eye = on. Sessions survive quitting Karabasan and restarts.
        """, style: .informational)
    }

    // MARK: Notifications and alerts

    private func notify(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    private func alert(_ title: String, _ text: String, style: NSAlert.Style = .warning) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.alertStyle = style
        a.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }

    // MARK: State persistence

    private func saveState(_ expiresAt: Date?) {
        let content = expiresAt.map { String($0.timeIntervalSince1970) } ?? "indefinite"
        try? content.write(toFile: stateFile, atomically: true, encoding: .utf8)
    }

    private func clearState() {
        try? FileManager.default.removeItem(atPath: stateFile)
    }

    /// nil for indefinite, a Date for timed, .distantPast if there is no state
    private func loadState() -> Date? {
        guard let content = try? String(contentsOfFile: stateFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines) else { return .distantPast }
        if content == "indefinite" { return nil }
        if let ts = Double(content) { return Date(timeIntervalSince1970: ts) }
        return .distantPast
    }

    // MARK: Display assertion (keeps the screen awake)

    private func createDisplayAssertion() {
        guard assertionID == 0 else { return }
        IOPMAssertionCreateWithName(
            kIOPMAssertPreventUserIdleDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "Karabasan keeps the display awake" as CFString,
            &assertionID
        )
    }

    private func releaseDisplayAssertion() {
        guard assertionID != 0 else { return }
        IOPMAssertionRelease(assertionID)
        assertionID = 0
    }

    // MARK: pmset SleepDisabled

    @discardableResult
    private func setSleepDisabled(_ disabled: Bool) -> Bool {
        if sudoPmset(["-a", "disablesleep", disabled ? "1" : "0"]) { return true }
        permissionsOK = false
        reportSudoFailure()
        return false
    }

    private func reportSudoFailure(lowPower: Bool = false) {
        guard !sudoFailureReported else { return }
        sudoFailureReported = true
        let a = NSAlert()
        if lowPower {
            a.messageText = "Karabasan can't turn on Low Power Mode"
            a.informativeText = """
            Sleep is blocked, but switching Low Power Mode on battery needs a one-time permission \
            (the one granted for an earlier version only covers sleep).
            """
        } else {
            a.messageText = "Karabasan can't change sleep settings"
            a.informativeText = """
            It needs a one-time permission to turn sleep on and off without your password.

            To turn sleep back on right now, run in Terminal:
            sudo pmset -a disablesleep 0
            """
        }
        a.alertStyle = .warning
        a.addButton(withTitle: "Grant Permission…")
        a.addButton(withTitle: "Not Now")
        NSApp.activate(ignoringOtherApps: true)
        if a.runModal() == .alertFirstButtonReturn { grantPermissions() }
    }

    // MARK: Cleanup

    func applicationWillTerminate(_ notification: Notification) {
        // The session itself outlives the app by design; the screen state doesn't.
        if !System.lidClosed() { restoreBrightness() }
        releaseDisplayAssertion()
        expiryTimer?.invalidate()
        tickTimer?.invalidate()
        pollTimer?.invalidate()
    }
}

// MARK: - Entry

if CommandLine.arguments.contains("--diagnose") {
    let p = System.power()
    let builtin = System.builtinDisplay()
    let report: [String: Any] = [
        "lidClosed": System.lidClosed(),
        "hasLid": System.hasLid(),
        "externalDisplay": System.hasExternalDisplay(),
        "onBattery": p.onBattery,
        "batteryPercent": p.percent ?? -1,
        "charging": p.charging,
        "sleepDisabled": System.sleepDisabled(),
        "batteryLowPowerSetting": System.batteryLowPowerSetting() ?? -1,
        "lowPowerModeActive": ProcessInfo.processInfo.isLowPowerModeEnabled,
        "thermalState": ProcessInfo.processInfo.thermalState.rawValue,
        "builtinBrightness": builtin.flatMap(Brightness.get) ?? -1,
        "permissions": Dictionary(uniqueKeysWithValues: sudoCommands.map { ($0, sudoAllows($0)) }),
    ]
    let data = try! JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
    print(String(data: data, encoding: .utf8)!)
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = KarabasanApp()
app.delegate = delegate
app.run()
