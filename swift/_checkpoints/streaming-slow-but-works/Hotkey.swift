import Cocoa

/// Hold-to-talk global hotkey listener.
///
/// Default key: Right Option. Modifier-only keys arrive as flagsChanged
/// events. We watch the device-dependent bit (e.g. `NX_DEVICERALTKEYMASK`
/// = 0x40 for Right Option) directly — the high-level `.option` bit fires
/// for either Left or Right Option, which is wrong for a chord key.
///
/// **Why CGEventTap, not NSEvent.addGlobalMonitorForEvents:** The NSEvent
/// global monitor requires Input Monitoring (kIOHIDRequestTypeListenEvent)
/// permission. On macOS 26 + ad-hoc-signed apps the
/// `IOHIDRequestAccess`-driven prompt silently no-ops once you've answered
/// it earlier under a different cdhash, and adding the app via Settings →
/// Input Monitoring → "+" doesn't always rewire the entry to the current
/// binary. CGEventTap reads the same flagsChanged stream but is gated by
/// Accessibility instead, which the user already needs for synthetic Cmd+V
/// in `Inserter`, so there's no second permission to chase.
final class Hotkey {
    private let onPress: () -> Void
    private let onRelease: () -> Void
    private var modifierMask: UInt64
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var isHeld = false

    init(onPress: @escaping () -> Void,
         onRelease: @escaping () -> Void,
         option: HotkeyOption = .rightOption) {
        self.onPress = onPress
        self.onRelease = onRelease
        self.modifierMask = UInt64(option.modifierMask)
    }

    func setOption(_ option: HotkeyOption) {
        modifierMask = UInt64(option.modifierMask)
        isHeld = false  // reset in case key was held during change
    }

    /// Called once after `start()` to surface install success/failure to the
    /// UI without resorting to NSLog (which `log show` filters on ad-hoc apps).
    var onInstallStatus: ((Bool, String) -> Void)?

    func start() {
        let mask = CGEventMask(1 << CGEventType.flagsChanged.rawValue)
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon = refcon else { return Unmanaged.passUnretained(event) }
            let me = Unmanaged<Hotkey>.fromOpaque(refcon).takeUnretainedValue()
            // macOS disables event taps that take too long or are interrupted.
            // Re-enable so we keep receiving hotkey events after the first one.
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let tap = me.eventTap {
                    CGEvent.tapEnable(tap: tap, enable: true)
                }
                return nil
            }
            me.handle(event)
            return Unmanaged.passUnretained(event)
        }
        guard let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: selfPtr
        ) else {
            onInstallStatus?(false, "Hotkey blocked — toggle Accessibility off + on")
            return
        }
        self.eventTap = tap
        let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        self.runLoopSource = src
        CFRunLoopAddSource(CFRunLoopGetCurrent(), src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        onInstallStatus?(true, "")
    }

    func stop() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let src = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), src, .commonModes)
        }
        eventTap = nil
        runLoopSource = nil
    }

    private func handle(_ event: CGEvent) {
        // CGEvent.flags is a CGEventFlags bitfield. The device-dependent bits
        // (Right Option = 0x40 etc.) live alongside the high-level modifier
        // bits in the same raw value.
        let flags = UInt64(event.flags.rawValue)
        let nowDown = (flags & modifierMask) != 0
        if nowDown && !isHeld {
            isHeld = true
            onPress()
        } else if !nowDown && isHeld {
            isHeld = false
            onRelease()
        }
    }
}
