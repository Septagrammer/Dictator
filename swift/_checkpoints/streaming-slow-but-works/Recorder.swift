import AVFoundation
import CoreAudio
import Foundation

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
final class Recorder {
    private var engine: AVAudioEngine!
    private let lock = NSLock()
    private var samples: [Float] = []
    private var isRecording = false
    private var configChangeObserver: NSObjectProtocol?

    let targetSampleRate: Double = 16_000
    private lazy var targetFormat: AVAudioFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: targetSampleRate,
        channels: 1,
        interleaved: false
    )!

    deinit {
        if let obs = configChangeObserver {
            NotificationCenter.default.removeObserver(obs)
        }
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

    func start() {
        lock.lock()
        defer { lock.unlock() }
        guard !isRecording else { return }
        samples.removeAll(keepingCapacity: true)

        // Fresh engine every start — see class-level doc. The old engine (if any)
        // is released; its inputNode tap and any cached device format go with it.
        if let obs = configChangeObserver {
            NotificationCenter.default.removeObserver(obs)
            configChangeObserver = nil
        }
        engine = AVAudioEngine()

        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        let deviceName = defaultInputDeviceName()
        NSLog("Recorder: input device='\(deviceName)' format=\(inputFormat)")

        // 0-sample-rate format = device-in-transition (e.g. AirPods switching
        // between SCO/A2DP profiles). Bail out cleanly instead of crashing in
        // AVAudioConverter's init.
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            NSLog("Recorder: invalid input format on '\(deviceName)' — device not ready")
            return
        }

        guard let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            NSLog("Recorder: AVAudioConverter init failed (input: \(inputFormat), device: \(deviceName))")
            return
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
            self.lock.lock()
            self.samples.append(contentsOf: UnsafeBufferPointer(start: ch0, count: count))
            self.lock.unlock()
        }

        do {
            try engine.start()
            isRecording = true

            // If macOS reroutes audio mid-recording (AirPods disconnect, system
            // default switches), the engine fires this notification and stops
            // delivering frames. We just stop and let the next push-to-talk
            // rebuild cleanly. Silent dropout is worse than a missed half-press.
            configChangeObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: engine,
                queue: .main
            ) { [weak self] _ in
                NSLog("Recorder: audio config changed mid-recording — stopping pipeline")
                _ = self?.stop()
            }
        } catch {
            NSLog("Recorder: engine.start failed on '\(deviceName)': \(error)")
            input.removeTap(onBus: 0)
        }
    }

    /// Non-destructive copy of captured samples so far — used for streaming
    /// transcription mid-recording. Safe to call concurrently with the tap.
    func snapshot() -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        return samples
    }

    func stop() -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        guard isRecording else { return [] }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        isRecording = false
        if let obs = configChangeObserver {
            NotificationCenter.default.removeObserver(obs)
            configChangeObserver = nil
        }
        let result = samples
        samples.removeAll(keepingCapacity: false)
        return result
    }
}
