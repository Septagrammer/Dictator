import ApplicationServices
import AVFoundation
import Cocoa
import IOKit.hid

enum Permissions {
    /// Trigger the macOS Microphone permission prompt + force a real TCC
    /// registration.
    ///
    /// Two-step approach (each step alone is insufficient):
    ///
    /// 1. `AVCaptureDevice.requestAccess(for: .audio)` — shows the prompt only
    ///    when status is `.notDetermined`. AVAudioEngine alone NEVER shows it.
    ///
    /// 2. Briefly start an `AVCaptureSession` with the default audio device.
    ///    Required because on macOS 26+ the prompt step can return
    ///    `.authorized` from inherited/parent-process state without ever
    ///    creating a real TCC entry — the app then doesn't appear in
    ///    Privacy → Microphone, capture is silent, and there's no manual «+»
    ///    button anymore. Spinning up a real capture session forces the OS
    ///    to either prompt (creating the entry) or explicitly deny.
    static func requestMicrophone() {
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                Task { @MainActor in forceMicrophoneTCCEntry() }
            }
        } else {
            forceMicrophoneTCCEntry()
        }
    }

    private static var tccProbeSession: AVCaptureSession?

    private static func forceMicrophoneTCCEntry() {
        guard let device = AVCaptureDevice.default(for: .audio),
              let input = try? AVCaptureDeviceInput(device: device) else { return }
        let session = AVCaptureSession()
        guard session.canAddInput(input) else { return }
        session.addInput(input)
        tccProbeSession = session
        DispatchQueue.global(qos: .utility).async {
            session.startRunning()
            Thread.sleep(forTimeInterval: 0.5)
            session.stopRunning()
            DispatchQueue.main.async {
                tccProbeSession = nil
            }
        }
    }

    /// Trigger the macOS Accessibility permission prompt. Shows the system
    /// dialog with an "Open System Settings" button on first call when not
    /// yet trusted. Subsequent calls (if already trusted) are no-ops.
    static func requestAccessibility() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
    }

    static var isAccessibilityTrusted: Bool {
        AXIsProcessTrustedWithOptions(nil)
    }

    /// Trigger the Input Monitoring permission prompt. Required (since 10.15)
    /// for `NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged)` to
    /// actually receive modifier-key events from other apps. Without this,
    /// hotkey press may register but release won't.
    static func requestInputMonitoring() {
        IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
    }

    static var inputMonitoringStatus: IOHIDAccessType {
        IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)
    }
}
