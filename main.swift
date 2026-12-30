import AppKit
import IOKit
import IOKit.ps
import IOKit.pwr_mgt
import ServiceManagement
import notify

// MARK: - Sleep blocking

/// Keeps the Mac awake while idle and can also block sleep when the lid closes.
/// The display can still turn off.
///
/// Two layers:
///  1. Basic, no password: power assertions plus the kernel's lid-close override.
///     macOS can still override this one, e.g. when a display is plugged in or
///     unplugged while the lid is closed.
///  2. Full block, admin password once: macOS's global sleep switch
///     (`pmset disablesleep`), which nothing overrides. Needs the rule at `rulePath`.
///     To remove it again: sudo rm /etc/sudoers.d/alwayson
final class SleepBlocker {
    static let rulePath = "/etc/sudoers.d/alwayson"

    private enum Maintenance {
        case lidOverride, retryPolicy, verifyPolicy

        var interval: TimeInterval { self == .verifyPolicy ? 30 : 2 }
    }

    private var running = false
    private var idleSleepAssertion: IOPMAssertionID?
    private var systemSleepAssertion: IOPMAssertionID?
    private var rootDomain: io_connect_t = 0
    private var lidSleepDisabled: Bool?
    private var wakeObserver: NSObjectProtocol?
    private var displayObserver: NSObjectProtocol?
    private var powerSourceToken: Int32?
    private var maintenance: Maintenance?
    private var timer: Timer?
    private var activity: NSObjectProtocol?
    private var failedFullBlockRequest: Bool?

    /// False if macOS refused the last change to lid-close sleep.
    private(set) var lidOverrideOK = true

    /// True once the one-time admin rule is in place.
    var hasAdminRule: Bool { FileManager.default.fileExists(atPath: Self.rulePath) }

    /// True if the rule exists but macOS would not let us use it.
    var fullBlockBroken: Bool { hasAdminRule && failedFullBlockRequest != nil }

    var allowLidSleepOnBattery: Bool {
        get { UserDefaults.standard.bool(forKey: "allowLidSleepOnBattery") }
        set {
            UserDefaults.standard.set(newValue, forKey: "allowLidSleepOnBattery")
            refresh()
        }
    }

    func start() {
        guard !running else { return }
        running = true
        idleSleepAssertion = hold(kIOPMAssertionTypePreventUserIdleSystemSleep)
        failedFullBlockRequest = nil

        let refreshOnNotification: (Notification) -> Void = { [weak self] _ in self?.refresh() }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main, using: refreshOnNotification)
        displayObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main, using: refreshOnNotification)

        var token: Int32 = 0
        // Battery updates let us lift the full block at 5% between checks.
        let status = notify_register_dispatch(kIOPSNotifyTimeRemaining, &token, .main) { [weak self] _ in
            self?.refresh()
        }
        if status == NOTIFY_STATUS_OK { powerSourceToken = token }
        refresh()
    }

    func stop() {
        guard running else { return }
        running = false
        scheduleMaintenance(nil)
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        if let displayObserver { NotificationCenter.default.removeObserver(displayObserver) }
        if let powerSourceToken { notify_cancel(powerSourceToken) }
        wakeObserver = nil
        displayObserver = nil
        powerSourceToken = nil

        if let idleSleepAssertion { IOPMAssertionRelease(idleSleepAssertion) }
        idleSleepAssertion = nil
        setSystemSleepBlock(false)
        if hasAdminRule { _ = setFullBlock(false) }
        applyLidSleepOverride(false)
        if rootDomain != 0 {
            IOServiceClose(rootDomain)
            rootDomain = 0
        }
    }

    private func refresh() {
        guard running else { return }
        let adminRule = hasAdminRule
        let allowBatterySleep = allowLidSleepOnBattery
        let needsPowerInfo = adminRule || allowBatterySleep
        let info = needsPowerInfo ? IOPSCopyPowerSourcesInfo()?.takeRetainedValue() : nil
        let powerSource = info.flatMap { IOPSGetProvidingPowerSourceType($0)?.takeUnretainedValue() }
            .map { $0 as String }
        let onBattery = powerSource == kIOPMBatteryPowerKey
        let blockLid = !(allowBatterySleep && (onBattery || powerSource == nil))
        // Full Sleep Block bypasses macOS's critical-battery sleep.
        let blockFully = adminRule && blockLid && !(onBattery && info.map(batteryIsCritical) == true)

        setSystemSleepBlock(blockLid)
        // Arm the basic override before releasing the full block. When allowing
        // sleep, release the full block first so a closed lid can trigger sleep.
        if blockLid { applyLidSleepOverride(true) }
        let fullBlockConfirmed = !adminRule || setFullBlock(blockFully)
        if !blockLid && fullBlockConfirmed { applyLidSleepOverride(false) }

        let missingPowerUpdates = needsPowerInfo && (powerSource == nil || powerSourceToken == nil)
        let missingAssertion = blockLid && !blockFully && systemSleepAssertion == nil
        let failedLidRelease = !blockLid && !lidOverrideOK
        if !fullBlockConfirmed || missingPowerUpdates || missingAssertion || failedLidRelease {
            scheduleMaintenance(.retryPolicy)
        } else if blockLid && !blockFully {
            scheduleMaintenance(adminRule ? .retryPolicy : .lidOverride)
        } else {
            scheduleMaintenance(blockFully ? .verifyPolicy : nil)
        }
    }

    private func scheduleMaintenance(_ next: Maintenance?) {
        guard maintenance != next else { return }
        maintenance = next
        timer?.invalidate()
        timer = nil

        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        guard let next else { return }
        if next != .verifyPolicy {
            activity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep, reason: "Maintaining sleep overrides")
        }

        let timer = Timer(timeInterval: next.interval, repeats: true) { [weak self] _ in
            // powerd can reset the basic override without a display change notification.
            if next == .lidOverride { self?.applyLidSleepOverride(true) }
            else { self?.refresh() }
        }
        timer.tolerance = next.interval / 4
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    // MARK: Basic layer

    private func hold(_ type: String) -> IOPMAssertionID? {
        var id: IOPMAssertionID = 0
        let result = IOPMAssertionCreateWithName(
            type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), "AlwaysOn: never sleep" as CFString, &id)
        return result == kIOReturnSuccess ? id : nil
    }

    private func setSystemSleepBlock(_ blocked: Bool) {
        if blocked && systemSleepAssertion == nil {
            systemSleepAssertion = hold(kIOPMAssertionTypePreventSystemSleep)
        } else if !blocked, let systemSleepAssertion {
            IOPMAssertionRelease(systemSleepAssertion)
            self.systemSleepAssertion = nil
        }
    }

    private func applyLidSleepOverride(_ disabled: Bool) {
        guard disabled || lidSleepDisabled != false else { return }
        lidOverrideOK = setLidSleep(disabled: disabled)
        lidSleepDisabled = lidOverrideOK ? disabled : nil
    }

    /// Tells the kernel's power manager whether closing the lid should put the Mac to sleep.
    private func setLidSleep(disabled: Bool) -> Bool {
        if rootDomain == 0 {
            let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
            guard service != 0 else { return false }
            defer { IOObjectRelease(service) }
            guard IOServiceOpen(service, mach_task_self_, 0, &rootDomain) == KERN_SUCCESS else {
                rootDomain = 0
                return false
            }
        }
        let setClamshellSleepState: UInt32 = 12 // kPMSetClamshellSleepState, IOKit/pwr_mgt/IOPMLibDefs.h
        var input: UInt64 = disabled ? 1 : 0
        var outputCount: UInt32 = 0
        let result = IOConnectCallScalarMethod(rootDomain, setClamshellSleepState, &input, 1, nil, &outputCount)
        if result != KERN_SUCCESS {
            IOServiceClose(rootDomain) // reconnect on the next attempt
            rootDomain = 0
        }
        return result == KERN_SUCCESS
    }

    // MARK: Full block

    /// Asks for the admin password once and installs a rule that allows exactly two
    /// commands without a password: `pmset -a disablesleep 0` and `... 1`.
    func installAdminRule() -> Bool {
        let rule = "#\(getuid()) ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1"
        // Checked with visudo before it is put in place, so a bad rule can never break sudo.
        let shell = "t=$(/usr/bin/mktemp) && /usr/bin/printf '%s\\n' '\(rule)' > $t"
            + " && /usr/sbin/visudo -cf $t >/dev/null"
            + " && /usr/bin/install -m 0440 -o root -g wheel $t \(Self.rulePath)"
            + "; s=$?; /bin/rm -f $t; exit $s"
        let prompt = "Always On needs your password once so it can switch off sleep completely. "
            + "It adds a rule that lets it change that one macOS setting without asking again."
        let source = "do shell script \(quoted(shell)) with prompt \(quoted(prompt)) with administrator privileges"
        // Keep the scripting runtime out of the long-lived menu bar process.
        let installed = runCommand("/usr/bin/osascript", arguments: ["-e", source])
        failedFullBlockRequest = nil
        refresh()
        return installed && hasAdminRule
    }

    private func quoted(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// Returns true once the kernel reports the requested sleep setting.
    private func setFullBlock(_ on: Bool) -> Bool {
        if sleepIsDisabled() == on {
            failedFullBlockRequest = nil
            return true
        }
        guard failedFullBlockRequest != on else { return false }
        let changed = runCommand("/usr/bin/sudo", arguments: ["-n", "/usr/bin/pmset", "-a", "disablesleep", on ? "1" : "0"])
        failedFullBlockRequest = changed ? nil : on
        return changed && sleepIsDisabled() == on
    }

    private func runCommand(_ executable: String, arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }

    private func sleepIsDisabled() -> Bool? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        let value = IORegistryEntryCreateCFProperty(service, "SleepDisabled" as CFString, kCFAllocatorDefault, 0)
        return (value?.takeRetainedValue() as? Bool) ?? false
    }

    private func batteryIsCritical(_ info: CFTypeRef) -> Bool {
        guard let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef]
        else { return false }
        for source in sources {
            if let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
               let current = description[kIOPSCurrentCapacityKey] as? Int,
               let max = description[kIOPSMaxCapacityKey] as? Int, max > 0 {
                return current * 100 / max <= 5
            }
        }
        return false
    }
}

// MARK: - Idle display dimming

final class IdleDisplayDimming {
    private typealias ReadBrightness = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias WriteBrightness = @convention(c) (CGDirectDisplayID, Float) -> Int32

    // Load the private API only when the user enables this mode.
    private static let brightnessAPI: (read: ReadBrightness, write: WriteBrightness)? = {
        guard let framework = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)
        else { return nil }
        guard let read = dlsym(framework, "DisplayServicesGetBrightness"),
              let write = dlsym(framework, "DisplayServicesSetBrightness") else {
            dlclose(framework)
            return nil
        }
        return (unsafeBitCast(read, to: ReadBrightness.self), unsafeBitCast(write, to: WriteBrightness.self))
    }()

    private let dimBrightness: Float = 0
    private let powerManagement = IOPMFindPowerManagement(mach_port_t(MACH_PORT_NULL))
    private var display: CGDirectDisplayID = 0
    private var assertion: IOPMAssertionID?
    private var timer: Timer?
    private var dimDelayStart: TimeInterval = 0
    private var savedBrightness: Float?
    var isRunning: Bool { assertion != nil }

    func start() {
        guard !isRunning,
              let builtIn = NSScreen.screens.lazy.compactMap({
                  ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
              }).first(where: { CGDisplayIsBuiltin($0) != 0 }),
              brightness(on: builtIn) != nil else { return }

        var id: IOPMAssertionID = 0
        guard IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn), "Always On: idle display dimming" as CFString, &id
        ) == kIOReturnSuccess else { return }
        assertion = id
        display = builtIn
        dimDelayStart = ProcessInfo.processInfo.systemUptime
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.updateBrightness() }
        timer.tolerance = 0.2
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        restoreBrightness()
        if let assertion { IOPMAssertionRelease(assertion) }
        assertion = nil
    }

    private func brightness(on display: CGDirectDisplayID) -> Float? {
        var value: Float = 0
        guard Self.brightnessAPI?.read(display, &value) == 0, (0...1).contains(value) else { return nil }
        return value
    }

    /// When macOS would turn the display off on the current power source. Never if the user chose that.
    private func displayOffDelay() -> TimeInterval {
        var minutes: UInt = 0
        guard IOPMGetAggressiveness(powerManagement, UInt(kPMMinutesToDim), &minutes) == kIOReturnSuccess,
              minutes > 0 else { return .infinity }
        return TimeInterval(minutes) * 60
    }

    /// Video players and calls hold these assertions so macOS leaves the display on.
    private func anotherAppKeepsDisplayAwake() -> Bool {
        var result: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&result) == kIOReturnSuccess,
              let assertions = result?.takeRetainedValue() as? [Int32: [[String: Any]]] else { return false }
        let displayTypes = [kIOPMAssertionTypePreventUserIdleDisplaySleep, kIOPMAssertionTypeNoDisplaySleep]
        return assertions.contains { process, held in
            process != getpid() && held.contains {
                displayTypes.contains($0[kIOPMAssertionTypeKey] as? String ?? "")
                    && $0[kIOPMAssertionLevelKey] as? Int != kIOPMAssertionLevelOff
            }
        }
    }

    private func updateBrightness() {
        let idleDelay = displayOffDelay()
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
        guard idle >= idleDelay else {
            restoreBrightness()
            return
        }
        guard savedBrightness == nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if anotherAppKeepsDisplayAwake() {
            dimDelayStart = now // a full delay must pass after the video ends
            return
        }
        guard now - dimDelayStart >= idleDelay, CGDisplayIsActive(display) != 0,
              let current = brightness(on: display), current > dimBrightness else { return }
        if Self.brightnessAPI?.write(display, dimBrightness) == 0 {
            savedBrightness = current
        } else {
            stop()
        }
    }

    private func restoreBrightness() {
        guard let savedBrightness, let current = brightness(on: display) else { return }
        // Automatic brightness also moves the dimmed value, so only a brighter panel counts as a manual change.
        if current < savedBrightness,
           Self.brightnessAPI?.write(display, savedBrightness) != 0 { return }
        self.savedBrightness = nil
    }
}

// MARK: - Menu bar

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let blocker = SleepBlocker()
    private let displayDimming = IdleDisplayDimming()
    private var signalSources: [DispatchSourceSignal] = []

    /// Remembered across relaunches and reboots.
    private var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: "enabled") }
        set { UserDefaults.standard.set(newValue, forKey: "enabled") }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(clicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        // `kill`, logout and Ctrl-C should restore normal sleep too.
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { NSApp.terminate(nil) }
            source.resume()
            signalSources.append(source)
        }
        apply()
    }

    func applicationWillTerminate(_ notification: Notification) {
        displayDimming.stop()
        blocker.stop()
    }

    /// Left click toggles. Right click (or Control-click) opens the small menu.
    @objc private func clicked() {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            showMenu()
            return
        }
        enabled.toggle()
        apply()
        // Offer the full block the first time it is switched on, and never nag after that.
        if enabled && !blocker.hasAdminRule && !UserDefaults.standard.bool(forKey: "offeredFullBlock") {
            enableFullBlock()
        }
    }

    private func apply() {
        if enabled { blocker.start() } else { blocker.stop() }
        applyDisplayDimming()
        guard let button = statusItem.button else { return }
        let description = enabled ? "Always On: on" : "Always On: off"
        if let symbol = NSImage(systemSymbolName: enabled ? "cup.and.saucer.fill" : "cup.and.saucer",
                                accessibilityDescription: description) {
            let image = NSImage(size: NSSize(width: symbol.size.width, height: symbol.size.height + 2), flipped: false) { _ in
                symbol.draw(at: .zero, from: .zero, operation: .sourceOver, fraction: 1)
                return true
            }
            image.isTemplate = true
            image.accessibilityDescription = description
            button.image = image
        }
        button.appearsDisabled = !enabled
        button.toolTip = enabled
            ? "Always On is keeping this Mac awake. Click to turn off."
            : "Always On is off: this Mac sleeps normally. Click to turn on."
    }

    private func showMenu() {
        let menu = NSMenu()
        menu.addItem(disabledItem(enabled ? "Keep Awake: On" : "Keep Awake: Off"))
        if enabled && !blocker.lidOverrideOK {
            menu.addItem(disabledItem("⚠︎ macOS refused to change lid-close sleep"))
        }
        if blocker.fullBlockBroken {
            menu.addItem(disabledItem("⚠︎ Couldn't change Full Sleep Block"))
        }
        if !blocker.hasAdminRule {
            let setup = NSMenuItem(title: "Enable Full Sleep Block…", action: #selector(enableFullBlock), keyEquivalent: "")
            setup.target = self
            setup.toolTip = "Asks for your password once. Without it, macOS can still force sleep "
                + "when a display is plugged in or unplugged while the lid is closed."
            menu.addItem(setup)
        }
        menu.addItem(.separator())

        let lidSleep = NSMenuItem(title: "Allow Sleep on Battery With Lid Closed",
                                  action: #selector(toggleLidSleepOnBattery), keyEquivalent: "")
        lidSleep.target = self
        lidSleep.state = blocker.allowLidSleepOnBattery ? .on : .off
        menu.addItem(lidSleep)

        let dimDisplay = NSMenuItem(title: "Keep Display Awake and Dim When Idle",
                                    action: #selector(toggleDisplayDimming), keyEquivalent: "")
        dimDisplay.target = self
        dimDisplay.state = dimDisplayWhenIdle ? .on : .off
        menu.addItem(dimDisplay)
        if enabled && dimDisplayWhenIdle && !displayDimming.isRunning {
            menu.addItem(disabledItem("⚠︎ Built-in display dimming is unavailable"))
        }

        let login = NSMenuItem(title: "Launch at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Always On", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))

        // Attach the menu only for this one click so left click keeps toggling.
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    private func disabledItem(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    @objc private func toggleLidSleepOnBattery() {
        blocker.allowLidSleepOnBattery.toggle()
    }

    private var dimDisplayWhenIdle: Bool {
        get { UserDefaults.standard.bool(forKey: "dimDisplayWhenIdle") }
        set { UserDefaults.standard.set(newValue, forKey: "dimDisplayWhenIdle") }
    }

    private func applyDisplayDimming() {
        if enabled && dimDisplayWhenIdle { displayDimming.start() }
        else { displayDimming.stop() }
    }

    @objc private func toggleDisplayDimming() {
        if !dimDisplayWhenIdle {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Keep the display awake?"
            alert.informativeText = "Always On will keep the display powered and dim the built-in panel to zero when macOS would turn it off. "
                + "Set that time in System Settings > Lock Screen. "
                + "This uses more power than display sleep. While this is on, macOS does not start the screen saver "
                + "or turn the display off by itself, so the Mac does not lock on its own and the desktop can stay "
                + "unlocked while it looks off. Lock it yourself when you step away (Control-Command-Q)."
            alert.addButton(withTitle: "Keep Display Awake")
            alert.addButton(withTitle: "Cancel")
            alert.buttons[0].keyEquivalent = ""
            alert.buttons[1].keyEquivalent = "\u{1b}"
            NSApp.activate(ignoringOtherApps: true)
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        dimDisplayWhenIdle.toggle()
        applyDisplayDimming()
    }

    @objc private func enableFullBlock() {
        UserDefaults.standard.set(true, forKey: "offeredFullBlock")
        NSApp.activate(ignoringOtherApps: true)
        _ = blocker.installAdminRule()
    }

    @objc private func toggleLaunchAtLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            let alert = NSAlert(error: error)
            alert.messageText = "Couldn't change Launch at Login"
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
    }
}

// MARK: - Entry point

// A second copy would fight the first one over the same switch.
if let bundleID = Bundle.main.bundleIdentifier,
   NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
       .contains(where: { $0.processIdentifier != getpid() }) {
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory) // menu bar only, no Dock icon
app.run()
