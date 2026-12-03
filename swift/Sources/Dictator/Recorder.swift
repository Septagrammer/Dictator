import AVFoundation
import CoreAudio
import Foundation

/// The hardware boundary. Tests can drive the real Recorder lifecycle without
/// opening a microphone; callbacks still pass through its session ownership.
/// Lifecycle/configuration callbacks run on the main thread. stop() is
/// idempotent and drains already-running audio callbacks before returning.
protocol RecorderCaptureSession: AnyObject {
    func start(
        forceBuiltInMic: Bool,
        receiveSamples: @escaping ([Float]) -> Void,
        onConfigurationChange: @escaping () -> Void
    ) throws
    func stop()
}

/// Owns a hold-to-talk session and its audio. Lifecycle methods run on the main
/// thread; audio callbacks use only the sample lock. Hardware startup/teardown
/// must never hold that lock because either can wait for an audio callback.
final class Recorder {
    enum StartError: LocalizedError {
        case deviceNotReady
        case unsupportedInputFormat
        case interruptedDuringStartup
        case sessionNeedsRelease

        var errorDescription: String? {
            switch self {
            case .deviceNotReady:
                return "Microphone not ready - check the input device and try again"
            case .unsupportedInputFormat:
                return "Microphone format unavailable - select another input and try again"
            case .interruptedDuringStartup:
                return "Microphone changed during startup - press the hotkey again"
            case .sessionNeedsRelease:
                return "Finish the previous recording before starting again"
            }
        }
    }

    private let makeCaptureSession: () -> RecorderCaptureSession
    private var captureSession: RecorderCaptureSession?
    private enum State { case idle, starting, recording, interrupted }
    private var state = State.idle
    private let lock = NSLock()
    private var samples: [Float] = []
    private var generation: UInt64 = 0
    private var acceptingGeneration: UInt64?

    var forceBuiltInMic = true
    var onInterruption: (() -> Void)?
    var isRecording: Bool { state == .recording }

    init(makeCaptureSession: @escaping () -> RecorderCaptureSession = { AudioEngineCaptureSession() }) {
        self.makeCaptureSession = makeCaptureSession
    }

    deinit {
        captureSession?.stop()
    }

    /// A duplicate start preserves the existing session. Failed starts release
    /// hardware and throw, so callers must not publish a listening state.
    func start() throws {
        guard state == .idle else {
            if state == .recording { return }
            throw StartError.sessionNeedsRelease
        }
        let capture = makeCaptureSession()
        lock.lock()
        generation &+= 1
        let currentGeneration = generation
        acceptingGeneration = currentGeneration
        samples.removeAll(keepingCapacity: true)
        lock.unlock()
        captureSession = capture
        state = .starting

        do {
            try capture.start(
                forceBuiltInMic: forceBuiltInMic,
                receiveSamples: { [weak self] chunk in
                    guard let self else { return }
                    self.lock.lock()
                    defer { self.lock.unlock() }
                    guard self.acceptingGeneration == currentGeneration else { return }
                    self.samples.append(contentsOf: chunk)
                },
                onConfigurationChange: { [weak self] in
                    self?.haltKeepingSamples(generation: currentGeneration)
                }
            )
            guard state == .starting else { throw StartError.interruptedDuringStartup }
            state = .recording
        } catch {
            let failedCapture = captureSession
            captureSession = nil
            failedCapture?.stop()
            lock.lock()
            acceptingGeneration = nil
            samples.removeAll(keepingCapacity: true)
            lock.unlock()
            state = .idle
            throw error
        }
    }

    func snapshot() -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        return samples
    }

    func dropFirst(_ n: Int) {
        lock.lock()
        defer { lock.unlock() }
        samples.removeFirst(min(n, samples.count))
    }

    /// Drain any final callback before consuming audio. Route interruptions
    /// have already stopped hardware but retain the same buffer until release.
    func stop() -> [Float] {
        let capture = captureSession
        captureSession = nil
        capture?.stop()
        lock.lock()
        acceptingGeneration = nil
        let result = samples
        samples.removeAll(keepingCapacity: false)
        lock.unlock()
        state = .idle
        return result
    }

    private func haltKeepingSamples(generation: UInt64) {
        lock.lock()
        let isCurrent = acceptingGeneration == generation
        lock.unlock()
        guard isCurrent, let capture = captureSession else { return }
        let wasRecording = state == .recording
        state = .interrupted
        captureSession = nil
        capture.stop()
        lock.lock()
        acceptingGeneration = nil
        lock.unlock()
        if wasRecording { onInterruption?() }
    }
}

/// Push-to-talk recorder. Captures input via AVAudioEngine and downmixes to
/// mono float32 16 kHz — Whisper's expected format.
///
/// **Why the engine is recreated on every start()**:
/// AVAudioEngine binds its `inputNode` to the *current* default input device at
/// the moment the engine is built. When the user plugs in AirPods (or any
/// Bluetooth/USB headset) mid-app-session, macOS switches the system default
/// input, but a cached engine still points at the previous device's format —
/// `outputFormat(forBus: 0)` returns either the stale format or a 0-sample-rate
/// "disconnected" format, and AVAudioConverter init silently fails. Rebuilding
/// per session is cheap (~1ms) and guarantees we pick up the right device every
/// push-to-talk.
private final class AudioEngineCaptureSession: RecorderCaptureSession {
    private var engine: AVAudioEngine?
    private var tapInstalled = false
    private var configChangeObserver: NSObjectProtocol?

    /// Opt-in microphone diagnostics. Device names and levels are useful for
    /// debugging, but recording must not create a persistent log by default.
    private static func dbg(_ msg: String) {
        guard ProcessInfo.processInfo.environment["DICTATOR_DEBUG_LOG"] == "1" else { return }
        let path = (NSHomeDirectory() as NSString).appendingPathComponent(".dictator-debug.log")
        let line = "\(Date()) \(msg)\n"
        if let data = line.data(using: .utf8) {
            if let fh = FileHandle(forWritingAtPath: path) {
                fh.seekToEndOfFile(); fh.write(data); fh.closeFile()
            } else {
                try? data.write(to: URL(fileURLWithPath: path))
            }
        }
    }

    let targetSampleRate: Double = 16_000
    private lazy var targetFormat: AVAudioFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: targetSampleRate,
        channels: 1,
        interleaved: false
    )!

    deinit {
        stop()
    }

    /// Human-readable name of the current default input device. Used in error
    /// logs so we can tell from the console whether "no mic input" was the
    /// MacBook mic or the AirPods.
    private func defaultInputDeviceName() -> String {
        var deviceID: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let s = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &deviceID
        )
        guard s == noErr, deviceID != 0 else { return "<unknown>" }

        // Safe CFString pattern: CoreAudio returns a +1 retained CFString here,
        // so we need Unmanaged<...>? and takeRetainedValue to balance the count.
        // (Passing a plain `var name: CFString` produces a UnsafeMutableRawPointer
        // warning and risks leaks / double-frees on object references.)
        var name: Unmanaged<CFString>?
        var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var nameAddr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let s2 = AudioObjectGetPropertyData(deviceID, &nameAddr, 0, nil, &nameSize, &name)
        if s2 == noErr, let n = name?.takeRetainedValue() {
            return n as String
        }
        return "<id \(deviceID)>"
    }

    /// AudioDeviceID of the built-in microphone (transport type "built-in"
    /// with at least one input stream), or nil if none is present (e.g. a Mac
    /// mini with only external inputs — then we fall back to the default).
    private static func builtInInputDeviceID() -> AudioDeviceID? {
        var size = UInt32(0)
        var devAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &devAddr, 0, nil, &size) == noErr,
            size > 0 else { return nil }

        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var devices = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &devAddr, 0, nil, &size, &devices) == noErr
        else { return nil }

        for dev in devices {
            // Needs an input stream to be a microphone at all.
            var streamSize = UInt32(0)
            var streamAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams,
                mScope: kAudioObjectPropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            )
            guard AudioObjectGetPropertyDataSize(dev, &streamAddr, 0, nil, &streamSize) == noErr,
                  streamSize > 0 else { continue }

            var transport: UInt32 = 0
            var tSize = UInt32(MemoryLayout<UInt32>.size)
            var tAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyTransportType,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            guard AudioObjectGetPropertyData(dev, &tAddr, 0, nil, &tSize, &transport) == noErr
            else { continue }

            if transport == kAudioDeviceTransportTypeBuiltIn { return dev }
        }
        return nil
    }

    func start(
        forceBuiltInMic: Bool,
        receiveSamples: @escaping ([Float]) -> Void,
        onConfigurationChange: @escaping () -> Void
    ) throws {
        // Fresh engine every start — see class-level doc. The old engine (if any)
        // is released; its inputNode tap and any cached device format go with it.
        if let obs = configChangeObserver {
            NotificationCenter.default.removeObserver(obs)
            configChangeObserver = nil
        }
        var engine = AVAudioEngine()
        self.engine = engine
        var input = engine.inputNode

        // Pin the HAL input unit to the built-in mic so AirPods etc. never
        // drag macOS onto the low-quality SCO profile. This is best-effort:
        // setting the device on an already-initialized AUHAL can leave its
        // output format at 0 Hz, which would kill capture. So we VERIFY the
        // format afterward and, if it went invalid, rebuild a fresh engine
        // on the default device — capture working beats capture on built-in.
        var inputFormat = input.outputFormat(forBus: 0)
        let builtIn = Self.builtInInputDeviceID()
        Self.dbg("start: forceBuiltIn=\(forceBuiltInMic) builtInID=\(builtIn.map(String.init) ?? "nil") defaultIn='\(defaultInputDeviceName())' preFmt=\(inputFormat.sampleRate)/\(inputFormat.channelCount)")
        if forceBuiltInMic, let builtIn = builtIn {
            do {
                // AUAudioUnit.setDeviceID reconfigures the HAL unit properly
                // (raw AudioUnitSetProperty on an already-pulled unit could
                // leave a 0 Hz / silent stream).
                try input.auAudioUnit.setDeviceID(builtIn)
                inputFormat = input.outputFormat(forBus: 0)
                Self.dbg("setDeviceID(\(builtIn)) OK postFmt=\(inputFormat.sampleRate)/\(inputFormat.channelCount)")
            } catch {
                Self.dbg("setDeviceID(\(builtIn)) THREW \(error)")
                inputFormat = input.outputFormat(forBus: 0)
            }
            if inputFormat.sampleRate <= 0 || inputFormat.channelCount == 0 {
                Self.dbg("invalid fmt after pin — rebuilding on default")
                engine = AVAudioEngine()
                self.engine = engine
                input = engine.inputNode
                inputFormat = input.outputFormat(forBus: 0)
            }
        }
        let deviceName = defaultInputDeviceName()
        NSLog("Recorder: input device='\(deviceName)' forceBuiltIn=\(forceBuiltInMic) format=\(inputFormat)")

        // 0-sample-rate format = device-in-transition (e.g. AirPods switching
        // between SCO/A2DP profiles). Bail out cleanly instead of crashing in
        // AVAudioConverter's init.
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            NSLog("Recorder: invalid input format on '\(deviceName)' — device not ready")
            throw Recorder.StartError.deviceNotReady
        }

        guard let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            NSLog("Recorder: AVAudioConverter init failed (input: \(inputFormat), device: \(deviceName))")
            throw Recorder.StartError.unsupportedInputFormat
        }

        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] inputBuffer, _ in
            guard let self = self else { return }

            let outFrames = AVAudioFrameCount(
                ceil(Double(inputBuffer.frameLength) * self.targetSampleRate / inputFormat.sampleRate)
            )
            guard outFrames > 0,
                  let outBuffer = AVAudioPCMBuffer(pcmFormat: self.targetFormat, frameCapacity: outFrames)
            else { return }

            // Reset is critical: without it, after endOfStream on the first
            // call, the converter remains "closed" and all subsequent calls
            // return 0 output frames. Resetting clears internal stream state
            // so each tap callback is a fresh single-shot conversion.
            converter.reset()

            var error: NSError?
            var supplied = false
            converter.convert(to: outBuffer, error: &error) { _, status in
                if supplied {
                    status.pointee = .endOfStream
                    return nil
                }
                supplied = true
                status.pointee = .haveData
                return inputBuffer
            }

            if let error = error {
                NSLog("Recorder: convert error \(error)")
                return
            }

            let count = Int(outBuffer.frameLength)
            guard count > 0, let ch0 = outBuffer.floatChannelData?[0] else { return }
            receiveSamples(Array(UnsafeBufferPointer(start: ch0, count: count)))
        }
        tapInstalled = true

        do {
            try engine.start()

            // If macOS reroutes audio mid-recording (AirPods disconnect, system
            // default switches), the engine fires this notification and stops
            // delivering frames. We just stop and let the next push-to-talk
            // rebuild cleanly. Silent dropout is worse than a missed half-press.
            configChangeObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: engine,
                queue: .main
            ) { _ in
                NSLog("Recorder: audio config changed mid-recording — halting capture")
                onConfigurationChange()
            }
        } catch {
            NSLog("Recorder: engine.start failed on '\(deviceName)': \(error)")
            throw error
        }
    }

    func stop() {
        if tapInstalled {
            engine?.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        engine?.stop()
        if let obs = configChangeObserver {
            NotificationCenter.default.removeObserver(obs)
            configChangeObserver = nil
        }
        engine = nil
    }
}
