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
///     The menu calls this Reliable Mode, and removes the rule when it is unchecked.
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
    private var crashGuard: Process?

    /// False if macOS refused the last change to lid-close sleep.
    private(set) var lidOverrideOK = true

    /// True once the one-time admin rule is in place.
    var hasAdminRule: Bool { FileManager.default.fileExists(atPath: Self.rulePath) }

    /// True if the rule exists but macOS would not let us use it.
    var fullBlockBroken: Bool { hasAdminRule && failedFullBlockRequest != nil }

    /// True while macOS refuses every kind of sleep, whoever asked for that.
    var allSleepBlocked: Bool { sleepIsDisabled() == true }

    var stayAwakeWithLidClosed: Bool {
        get { UserDefaults.standard.object(forKey: "stayAwakeWithLidClosed") as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: "stayAwakeWithLidClosed")
            refresh()
        }
    }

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
        let blockLid = stayAwakeWithLidClosed && !(allowBatterySleep && (onBattery || powerSource == nil))
        // The full block bypasses macOS's critical-battery sleep.
        let blockFully = adminRule && blockLid && !(onBattery && info.flatMap(batteryPercent).map { $0 <= 5 } == true)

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
        let installed = runAsAdmin(shell, prompt: prompt)
        failedFullBlockRequest = nil
        refresh()
        return installed && hasAdminRule
    }

    /// Asks for the admin password, turns normal sleep back on, then removes the rule.
    func removeAdminRule() {
        let shell = "/usr/bin/pmset -a disablesleep 0 && /bin/rm -f \(Self.rulePath)"
        _ = runAsAdmin(shell, prompt: "Always On needs your password to turn off Reliable Mode and remove its rule.")
        failedFullBlockRequest = nil
        refresh()
    }

    /// Tries again to lift a block that is still in place after Always On was turned off.
    func restoreSleep() {
        guard !running else { return }
        failedFullBlockRequest = nil
        _ = setFullBlock(false)
    }

    private func runAsAdmin(_ shell: String, prompt: String) -> Bool {
        let source = "do shell script \(quoted(shell)) with prompt \(quoted(prompt)) with administrator privileges"
        // Keep the scripting runtime out of the long-lived menu bar process.
        return runCommand("/usr/bin/osascript", arguments: ["-e", source])
    }

    private func quoted(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// Returns true once the kernel reports the requested sleep setting.
    private func setFullBlock(_ on: Bool) -> Bool {
        if on { startCrashGuard() }
        if sleepIsDisabled() == on {
            failedFullBlockRequest = nil
            return true
        }
        guard failedFullBlockRequest != on else { return false }
        let changed = runCommand("/usr/bin/sudo", arguments: ["-n", "/usr/bin/pmset", "-a", "disablesleep", on ? "1" : "0"])
        failedFullBlockRequest = changed ? nil : on
        return changed && sleepIsDisabled() == on
    }

    /// The full block outlives this process, so a force-quit would leave sleep off.
    /// This shell waits until our end of its pipe closes, then turns sleep back on.
    private func startCrashGuard() {
        guard crashGuard?.isRunning != true else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "read -r _; exec /usr/bin/sudo -n /usr/bin/pmset -a disablesleep 0"]
        process.standardInput = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            crashGuard = process
        } catch {
            crashGuard = nil // the next check tries again
        }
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
}

private func batteryPercent(_ info: CFTypeRef) -> Int? {
    guard let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
    for source in sources {
        if let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
           let current = description[kIOPSCurrentCapacityKey] as? Int,
           let max = description[kIOPSMaxCapacityKey] as? Int, max > 0 {
            return current * 100 / max
        }
    }
    return nil
}

// MARK: - Idle display dimming

/// The parts of CoreBrightness' private KeyboardBrightnessClient used here. Optional, so a missing method is skipped.
@objc private protocol KeyboardBacklight {
    @objc optional func copyKeyboardBacklightIDs() -> [NSNumber]
    @objc optional func isKeyboardBuiltIn(_ keyboard: UInt64) -> Bool
    @objc optional func brightnessForKeyboard(_ keyboard: UInt64) -> Float
    @objc optional func setBrightness(_ brightness: Float, forKeyboard keyboard: UInt64) -> Bool
}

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

    private static let keyboardBacklight: KeyboardBacklight? = {
        guard dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_LAZY) != nil,
              let client = NSClassFromString("KeyboardBrightnessClient") as? NSObject.Type else { return nil }
        return unsafeBitCast(client.init(), to: KeyboardBacklight.self)
    }()

    private let dimBrightness: Float = 0
    private let powerManagement = IOPMFindPowerManagement(mach_port_t(MACH_PORT_NULL))
    private var display: CGDirectDisplayID = 0
    private var assertion: IOPMAssertionID?
    private var timer: Timer?
    private var dimDelayStart: TimeInterval = 0
    private var savedBrightness: Float?
    private var savedKeyboard: (id: UInt64, brightness: Float)?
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
    func displayOffDelay() -> TimeInterval {
        var minutes: UInt = 0
        guard IOPMGetAggressiveness(powerManagement, UInt(kPMMinutesToDim), &minutes) == kIOReturnSuccess,
              minutes > 0 else { return .infinity }
        return TimeInterval(minutes) * 60
    }

    /// Names of the other apps that ask macOS to leave the display on, such as video players and calls.
    func appsKeepingDisplayOn() -> [String] {
        var result: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&result) == kIOReturnSuccess,
              let assertions = result?.takeRetainedValue() as? [Int32: [[String: Any]]] else { return [] }
        let displayTypes = [kIOPMAssertionTypePreventUserIdleDisplaySleep, kIOPMAssertionTypeNoDisplaySleep]
        var names: Set<String> = []
        for (process, held) in assertions where process != getpid() {
            for assertion in held where displayTypes.contains(assertion[kIOPMAssertionTypeKey] as? String ?? "")
                && assertion[kIOPMAssertionLevelKey] as? Int != kIOPMAssertionLevelOff {
                // System services such as coreaudiod can hold an assertion for the app that needs it.
                let owner = assertion["AssertionOnBehalfOfPID"] as? Int32 ?? process
                names.insert(NSRunningApplication(processIdentifier: owner)?.localizedName
                    ?? assertion["Process Name"] as? String ?? "another app")
            }
        }
        return names.sorted()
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
        if !appsKeepingDisplayOn().isEmpty {
            dimDelayStart = now // a full delay must pass after the video ends
            return
        }
        guard now - dimDelayStart >= idleDelay, CGDisplayIsActive(display) != 0,
              let current = brightness(on: display), current > dimBrightness else { return }
        if Self.brightnessAPI?.write(display, dimBrightness) == 0 {
            savedBrightness = current
            dimKeyboard()
        } else {
            stop()
        }
    }

    private func dimKeyboard() {
        guard let backlight = Self.keyboardBacklight,
              let keyboard = backlight.copyKeyboardBacklightIDs?().map(\.uint64Value)
                  .first(where: { backlight.isKeyboardBuiltIn?($0) == true }),
              let current = backlight.brightnessForKeyboard?(keyboard), current > 0,
              backlight.setBrightness?(0, forKeyboard: keyboard) == true else { return }
        savedKeyboard = (keyboard, current)
    }

    private func restoreKeyboard() {
        guard let (keyboard, brightness) = savedKeyboard, let backlight = Self.keyboardBacklight,
              let current = backlight.brightnessForKeyboard?(keyboard) else { return }
        // A brighter keyboard means someone already changed it by hand.
        if current < brightness, backlight.setBrightness?(brightness, forKeyboard: keyboard) != true { return }
        savedKeyboard = nil
    }

    private func restoreBrightness() {
        restoreKeyboard()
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
            button.sendAction(on: [.leftMouseDown, .rightMouseUp])
        }
        // `kill`, logout and Ctrl-C should restore normal sleep too.
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { NSApp.terminate(nil) }
            source.resume()
            signalSources.append(source)
        }
        // Runs for the life of the app, because the blocker stops its own updates while paused.
        var token: Int32 = 0
        notify_register_dispatch(kIOPSNotifyTimeRemaining, &token, .main) { [weak self] _ in self?.apply() }
        apply()
    }

    func applicationWillTerminate(_ notification: Notification) {
        displayDimming.stop()
        blocker.stop()
    }

    /// A built-in panel that was missing at the start can appear when the lid opens.
    func applicationDidChangeScreenParameters(_ notification: Notification) {
        applyDisplayDimming()
    }

    /// Left click opens the menu. Right click (or Control-click) toggles.
    @objc private func clicked() {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            toggleEnabled()
        } else {
            showMenu()
        }
    }

    @objc private func toggleEnabled() {
        enabled.toggle()
        apply()
        // Offer Reliable Mode the first time it is switched on, and never nag after that.
        if enabled && !blocker.hasAdminRule && !UserDefaults.standard.bool(forKey: "offeredFullBlock") {
            setUpReliableMode()
        }
    }

    private var pauseOnLowBattery: Bool {
        get { UserDefaults.standard.object(forKey: "pauseOnLowBattery") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "pauseOnLowBattery") }
    }

    /// True while a low battery holds Always On back. Connecting power ends it.
    private var paused: Bool {
        guard enabled, pauseOnLowBattery, let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? == kIOPMBatteryPowerKey,
              let percent = batteryPercent(info) else { return false }
        return percent < 10
    }

    private func apply() {
        let paused = paused
        let active = enabled && !paused
        if active { blocker.start() } else { blocker.stop() }
        applyDisplayDimming()
        guard let button = statusItem.button else { return }
        let description = active ? "Always On: on" : paused ? "Always On: paused" : "Always On: off"
        if let symbol = NSImage(systemSymbolName: active ? "cup.and.saucer.fill" : "cup.and.saucer",
                                accessibilityDescription: description) {
            let image = NSImage(size: NSSize(width: symbol.size.width, height: symbol.size.height + 2), flipped: false) { _ in
                symbol.draw(at: .zero, from: .zero, operation: .sourceOver, fraction: 1)
                return true
            }
            image.isTemplate = true
            image.accessibilityDescription = description
            button.image = image
        }
        button.appearsDisabled = !active
        button.toolTip = active
            ? "Always On is keeping this Mac awake. Right-click to turn off."
            : paused ? "Always On is paused: battery below 10%. Right-click to turn off."
            : "Always On is off: this Mac sleeps normally. Right-click to turn on."
    }

    private func showMenu() {
        let active = enabled && !paused
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(item("Keep Mac Awake", #selector(toggleEnabled), checked: enabled))
        if !active && blocker.allSleepBlocked {
            menu.addItem(note("⚠︎ Sleep is still blocked"))
            if blocker.hasAdminRule {
                menu.addItem(item("Turn Sleep Back On", #selector(restoreSleep), level: 2))
            }
        } else {
            for line in statusLines() { menu.addItem(note(line)) }
        }
        menu.addItem(.separator())

        let lidOption = blocker.stayAwakeWithLidClosed
        menu.addItem(item("Stay Awake With Lid Closed", #selector(toggleLidOption), checked: lidOption, enabled: enabled))
        if enabled && !blocker.lidOverrideOK {
            menu.addItem(note("⚠︎ macOS refused to change lid-close sleep"))
        }
        menu.addItem(item("Also on Battery", #selector(toggleLidSleepOnBattery),
                          checked: !blocker.allowLidSleepOnBattery, enabled: enabled && lidOption, level: 2))
        menu.addItem(item("Reliable Mode (Asks for Password)", #selector(toggleReliableMode),
                          checked: blocker.hasAdminRule, enabled: enabled && lidOption, level: 2))
        if enabled && blocker.fullBlockBroken {
            menu.addItem(note("⚠︎ Couldn't change Reliable Mode", level: 3))
        }
        menu.addItem(item("Keep Desktop Unlocked, Only Dim Display", #selector(toggleDisplayDimming),
                          checked: dimDisplayWhenIdle, enabled: enabled))
        if active && dimDisplayWhenIdle && !displayDimming.isRunning {
            menu.addItem(note("⚠︎ Built-in display dimming is unavailable"))
        }
        menu.addItem(item("Pause Below 10% Battery", #selector(toggleLowBatteryPause),
                          checked: pauseOnLowBattery, enabled: enabled))
        menu.addItem(.separator())

        menu.addItem(item("Launch at Login", #selector(toggleLaunchAtLogin), checked: SMAppService.mainApp.status == .enabled))
        menu.addItem(.separator())
        menu.addItem(item("Always On Help", #selector(showHelp)))
        menu.addItem(NSMenuItem(title: "Quit Always On", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))

        // Attach the menu only for this one click so right click keeps toggling.
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    /// What Always On does right now, including what no option shows.
    private func statusLines() -> [String] {
        guard enabled else { return ["This Mac sleeps normally"] }
        if paused { return ["Paused: battery below 10%", "Sleeps normally until you connect power"] }
        var lines = ["Idle: never sleeps"]
        if !blocker.stayAwakeWithLidClosed {
            lines.append("Lid closed: sleeps")
        } else if blocker.allowLidSleepOnBattery {
            lines.append("Lid closed: awake on power, sleeps on battery")
        } else {
            lines.append("Lid closed: stays awake")
        }

        let displayBlockers = displayDimming.appsKeepingDisplayOn()
        if displayDimming.isRunning {
            let delay = displayDimming.displayOffDelay()
            if delay == .infinity {
                lines.append("Display: stays on, as set in Lock Screen")
            } else if !displayBlockers.isEmpty {
                lines.append("Display: kept on by \(displayBlockers.joined(separator: ", "))")
            } else {
                let otherDisplays = NSScreen.screens.count > 1 ? ", others stay on" : ""
                lines.append("Display: built-in dims after \(Int(delay / 60)) min\(otherDisplays)")
            }
            lines.append("Mac doesn't lock on its own")
        } else if !displayBlockers.isEmpty {
            lines.append("Display: kept on by \(displayBlockers.joined(separator: ", "))")
        } else {
            lines.append("Display: turns off as usual")
        }

        if blocker.allSleepBlocked {
            lines.append("Apple menu > Sleep is blocked")
        } else if blocker.hasAdminRule && blocker.stayAwakeWithLidClosed && !blocker.fullBlockBroken {
            lines.append("Reliable Mode: paused on battery")
        }
        return lines
    }

    private func item(_ title: String, _ action: Selector, checked: Bool = false,
                      enabled: Bool = true, level: Int = 0) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.state = checked ? .on : .off
        item.isEnabled = enabled
        item.indentationLevel = level
        return item
    }

    private func note(_ title: String, level: Int = 2) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        item.indentationLevel = level
        return item
    }

    @objc private func toggleLidOption() {
        blocker.stayAwakeWithLidClosed.toggle()
    }

    @objc private func toggleLidSleepOnBattery() {
        blocker.allowLidSleepOnBattery.toggle()
    }

    @objc private func toggleLowBatteryPause() {
        pauseOnLowBattery.toggle()
        apply()
    }

    @objc private func restoreSleep() {
        blocker.restoreSleep()
    }

    private var dimDisplayWhenIdle: Bool {
        get { UserDefaults.standard.bool(forKey: "dimDisplayWhenIdle") }
        set { UserDefaults.standard.set(newValue, forKey: "dimDisplayWhenIdle") }
    }

    private func applyDisplayDimming() {
        if enabled && !paused && dimDisplayWhenIdle { displayDimming.start() }
        else { displayDimming.stop() }
    }

    @objc private func toggleDisplayDimming() {
        if !dimDisplayWhenIdle {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Keep the desktop unlocked?"
            alert.informativeText = "This is for automation, AI agents and other apps that need to use the screen while you're away. "
                + "Most people don't need it.\n\n"
                + "Your Mac will not lock on its own, and anyone near it can use it, even when the display looks off. "
                + "Lock it yourself when you step away (Control-Command-Q).\n\n"
                + "The built-in display and keyboard light go dark when macOS would turn the display off. Other displays stay on. "
                + "This uses more power than turning the display off."
            alert.addButton(withTitle: "Keep Unlocked")
            alert.addButton(withTitle: "Cancel")
            alert.buttons[0].keyEquivalent = ""
            alert.buttons[1].keyEquivalent = "\u{1b}"
            NSApp.activate(ignoringOtherApps: true)
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        dimDisplayWhenIdle.toggle()
        applyDisplayDimming()
    }

    @objc private func toggleReliableMode() {
        if blocker.hasAdminRule { blocker.removeAdminRule() } else { setUpReliableMode() }
    }

    private func setUpReliableMode() {
        UserDefaults.standard.set(true, forKey: "offeredFullBlock")
        let alert = NSAlert()
        alert.messageText = "Set up Reliable Mode?"
        alert.informativeText = "Without it, your Mac can fall asleep if you plug in or unplug a display while the lid is closed.\n\n"
            + "macOS asks for your password once. While Reliable Mode is active, Apple menu > Sleep does nothing."
        alert.addButton(withTitle: "Set Up")
        alert.addButton(withTitle: "Not Now")
        alert.buttons[1].keyEquivalent = "\u{1b}"
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        _ = blocker.installAdminRule()
    }

    @objc private func showHelp() {
        let sections = [
            ("Keep Mac Awake",
             "Your Mac doesn't sleep when you leave it alone. The display still turns off as usual. "
                + "Right-click the cup to switch this on or off quickly."),
            ("Stay Awake With Lid Closed",
             "Closing the lid doesn't stop your work. Turn off Also on Battery if you carry your Mac in a bag, "
                + "because it can get warm and drain the battery."),
            ("Reliable Mode",
             "Without it, your Mac can fall asleep if you plug in or unplug a display while the lid is closed. "
                + "It needs your password once. While it's active, Apple menu > Sleep does nothing. "
                + "Even with Pause Below 10% Battery off, it pauses at 5%, so macOS can put your Mac to sleep."),
            ("Keep Desktop Unlocked, Only Dim Display",
             "For automation, AI agents and other apps that need to use the screen while you're away. "
                + "Normally your display turns off and your Mac can lock, which can stop them. With this on, "
                + "the built-in display and keyboard light go dark but the desktop stays usable. It doesn't dim during videos or calls, "
                + "and the menu names the app that keeps the display on. "
                + "Anyone near your Mac can use it, so lock it with Control-Command-Q when you leave."),
            ("Pause Below 10% Battery",
             "On battery below 10%, everything above pauses, so your Mac can sleep and lock before the battery runs out. "
                + "It continues when you connect power. Turn this off to keep working for longer."),
            ("Before you delete the app",
             "Turn off Reliable Mode to remove its password rule."),
        ]
        let text = NSMutableAttributedString()
        for (title, body) in sections {
            text.append(NSAttributedString(string: (text.length > 0 ? "\n\n" : "") + title + "\n", attributes: [
                .font: NSFont.boldSystemFont(ofSize: NSFont.systemFontSize), .foregroundColor: NSColor.labelColor]))
            text.append(NSAttributedString(string: body, attributes: [
                .font: NSFont.systemFont(ofSize: NSFont.systemFontSize), .foregroundColor: NSColor.labelColor]))
        }
        let label = NSTextField(wrappingLabelWithString: "")
        label.attributedStringValue = text
        label.preferredMaxLayoutWidth = 440
        label.frame.size = label.fittingSize

        let alert = NSAlert()
        alert.messageText = "Always On Help"
        alert.accessoryView = label
        alert.addButton(withTitle: "Done")
        // The menu greys out Reliable Mode while Always On is off, so its rule can be removed here too.
        if blocker.hasAdminRule { alert.addButton(withTitle: "Turn Off Reliable Mode…") }
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertSecondButtonReturn { blocker.removeAdminRule() }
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
