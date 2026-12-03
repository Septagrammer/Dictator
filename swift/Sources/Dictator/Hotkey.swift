import Cocoa

/// Platform boundary for tests that drive Hotkey routing without permissions
/// or synthetic keystrokes posted to the user's applications.
protocol HotkeyEventSource: AnyObject {
    var isAuthorized: Bool { get }
    var isInstalled: Bool { get }
    var isEnabled: Bool { get }
    var currentFlags: CGEventFlags { get }
    func install(_ handler: @escaping (CGEventType, CGEvent) -> Void) -> Bool
    func enable()
    func uninstall()
}

private final class SystemHotkeyEventSource: HotkeyEventSource {
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var handler: ((CGEventType, CGEvent) -> Void)?

    var isAuthorized: Bool { AXIsProcessTrusted() }
    var isInstalled: Bool { eventTap.map { CFMachPortIsValid($0) } ?? false }
    var isEnabled: Bool { eventTap.map { CGEvent.tapIsEnabled(tap: $0) } ?? false }
    var currentFlags: CGEventFlags { CGEventSource.flagsState(.combinedSessionState) }

    func install(_ handler: @escaping (CGEventType, CGEvent) -> Void) -> Bool {
        uninstall()
        self.handler = handler
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let source = Unmanaged<SystemHotkeyEventSource>.fromOpaque(refcon).takeUnretainedValue()
            source.handler?(type, event)
            return Unmanaged.passUnretained(event)
        }
        // Accessibility is also needed by the text insertion path. A listen-only
        // HID tap observes modifiers without consuming their normal behavior.
        guard let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: CGEventMask(1 << CGEventType.flagsChanged.rawValue),
            callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ), let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            self.handler = nil
            return false
        }
        eventTap = tap
        runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        enable()
        return isEnabled
    }

    func enable() {
        if let eventTap { CGEvent.tapEnable(tap: eventTap, enable: true) }
    }

    func uninstall() {
        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
            CFMachPortInvalidate(eventTap)
        }
        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }
        eventTap = nil
        runLoopSource = nil
        handler = nil
    }

    deinit { uninstall() }
}

/// Hold-to-talk listener. Entry points run on the main run loop.
///
/// One live tap, one release per accepted press, and no press from a key already
/// held during installation or key selection. Permission polling retries missing
/// taps and reconciles releases missed while the event stream was unavailable.
final class Hotkey {
    private let onPress: () -> Void
    private let onRelease: () -> Void
    private let source: HotkeyEventSource
    private var modifierMask: UInt64
    private var isRunning = false
    private var isHeld = false
    private var requiresRelease = false
    private var generation: UInt64 = 0
    private var lastInstallStatus: Bool?

    init(onPress: @escaping () -> Void,
         onRelease: @escaping () -> Void,
         option: HotkeyOption = .rightOption,
         source: HotkeyEventSource? = nil) {
        self.onPress = onPress
        self.onRelease = onRelease
        self.modifierMask = UInt64(option.modifierMask)
        self.source = source ?? SystemHotkeyEventSource()
    }

    var isInstalled: Bool { isRunning && source.isInstalled && source.isEnabled }

    /// Reports install/failure/recovery transitions, including permission changes.
    var onInstallStatus: ((Bool, String) -> Void)?

    func setOption(_ option: HotkeyOption) {
        let newMask = UInt64(option.modifierMask)
        guard newMask != modifierMask else { return }
        releaseIfHeld()
        modifierMask = newMask
        requiresRelease = isDown(source.currentFlags)
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        lastInstallStatus = nil
        refresh()
    }

    /// Called by the app's permission poll and disabled-tap callback.
    func refresh() {
        guard isRunning else { return }
        guard source.isAuthorized else {
            disconnect()
            reportStatus(false)
            return
        }
        if !source.isInstalled {
            disconnect()
            let installedGeneration = generation
            guard source.install({ [weak self] type, event in
                guard let self, self.isRunning, self.generation == installedGeneration else { return }
                self.receive(type, event)
            }) else {
                disconnect()
                reportStatus(false)
                return
            }
            requiresRelease = isDown(source.currentFlags)
        } else if !source.isEnabled {
            if !isHeld { requiresRelease = isDown(source.currentFlags) }
            source.enable()
        }
        guard source.isEnabled else {
            disconnect()
            reportStatus(false)
            return
        }
        reconcileCurrentFlags()
        reportStatus(true)
    }

    func stop() {
        isRunning = false
        disconnect()
        lastInstallStatus = nil
    }

    private func disconnect() {
        generation &+= 1
        source.uninstall()
        releaseIfHeld()
        requiresRelease = false
    }

    private func reportStatus(_ installed: Bool) {
        guard lastInstallStatus != installed else { return }
        lastInstallStatus = installed
        onInstallStatus?(installed, installed ? "" : "Hotkey blocked - allow Accessibility in System Settings")
    }

    private func receive(_ type: CGEventType, _ event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            refresh()
        } else if type == .flagsChanged {
            let nowDown = isDown(event.flags)
            if requiresRelease {
                if !nowDown { requiresRelease = false }
                return
            }
            if nowDown && !isHeld {
                isHeld = true
                onPress()
            } else if !nowDown {
                releaseIfHeld()
            }
        }
    }

    private func reconcileCurrentFlags() {
        if !isDown(source.currentFlags) {
            releaseIfHeld()
            requiresRelease = false
        }
    }

    private func isDown(_ flags: CGEventFlags) -> Bool {
        // Device-dependent bits distinguish left and right modifier keys.
        (flags.rawValue & modifierMask) != 0
    }

    private func releaseIfHeld() {
        guard isHeld else { return }
        isHeld = false
        onRelease()
    }
}
