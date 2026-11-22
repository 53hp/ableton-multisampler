import Foundation
import AppKit
import CoreAudio
import AudioToolbox
import AVFoundation

/// A running audio process that can be tapped.
struct AudioProcess: Identifiable, Hashable {
    var id: AudioObjectID
    var pid: pid_t
    var name: String
    var bundleID: String
}

enum TapError: LocalizedError {
    case noProcess
    case osStatus(String, OSStatus)

    var errorDescription: String? {
        switch self {
        case .noProcess:
            return "Ableton Live doesn't appear to be running, or it isn't playing any audio yet."
        case .osStatus(let what, let code):
            return "\(what) failed (OSStatus \(code)). Check that Multisampler has audio-recording permission in System Settings → Privacy & Security → Microphone."
        }
    }
}

/// Taps a single process's audio output using CoreAudio process taps (macOS 14.2+).
/// This records exactly what the target app sends to its output device — no virtual
/// audio driver, no routing, and the user still hears everything normally.
final class ProcessTap: @unchecked Sendable {

    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var aggregateID: AudioObjectID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?

    private(set) var format: AVAudioFormat?

    /// Guards `buffer` / `isCapturing`, which are touched from the realtime IO thread.
    private let lock = NSLock()
    private var isCapturing = false
    private var buffer: [Float] = []          // interleaved
    private var channelCount = 2

    /// Rolling peak (linear) since last read, for the level meter.
    private var meterPeak: Float = 0

    // MARK: - Process discovery

    static func runningAudioProcesses() -> [AudioProcess] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)

        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize) == noErr else { return [] }

        let count = Int(dataSize) / MemoryLayout<AudioObjectID>.size
        var ids = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize, &ids) == noErr else { return [] }

        let running = NSWorkspace.shared.runningApplications
        var out: [AudioProcess] = []

        for objID in ids {
            guard let pid: pid_t = objID.value(kAudioProcessPropertyPID) else { continue }
            let bundleID: String = objID.value(kAudioProcessPropertyBundleID) ?? ""
            let app = running.first { $0.processIdentifier == pid }
            let name = app?.localizedName
                ?? bundleID.split(separator: ".").last.map(String.init)
                ?? "PID \(pid)"
            out.append(AudioProcess(id: objID, pid: pid, name: name, bundleID: bundleID))
        }
        return out.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Finds Ableton Live among running audio processes.
    ///
    /// Matched on bundle identifier only (`com.ableton.live…`). Matching on the display
    /// name would also catch things like "Ecamm Live", and the old `?? processes.first`
    /// fallback silently picked whatever sorted first alphabetically — usually
    /// `AirPlayXPCHelper`, which produces no audio and no error.
    static func findAbleton() -> AudioProcess? {
        let procs = runningAudioProcesses()
        return procs.first { $0.bundleID.lowercased().hasPrefix("com.ableton.") }
            ?? procs.first { $0.name.lowercased().hasPrefix("ableton") }
    }

    // MARK: - Lifecycle

    func start(process: AudioProcess) throws {
        let description = CATapDescription(stereoMixdownOfProcesses: [process.id])
        description.uuid = UUID()
        description.name = "Multisampler Tap"
        // .unmuted: the target app keeps playing out of the speakers while we record.
        description.muteBehavior = .unmuted
        description.isPrivate = true

        var status = AudioHardwareCreateProcessTap(description, &tapID)
        guard status == noErr, tapID != kAudioObjectUnknown else {
            throw TapError.osStatus("AudioHardwareCreateProcessTap", status)
        }

        guard let tapFormat: AVAudioFormat = tapStreamFormat() else {
            throw TapError.osStatus("kAudioTapPropertyFormat", -1)
        }
        format = tapFormat
        channelCount = Int(tapFormat.channelCount)

        // The tap has to live inside an aggregate device to be pulled by an IOProc.
        // Clock it against the current default output device.
        let outputUID = Self.defaultOutputDeviceUID() ?? ""
        let aggUID = UUID().uuidString
        let aggDescription: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Multisampler Capture",
            kAudioAggregateDeviceUIDKey: aggUID,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapDriftCompensationKey: true,
                kAudioSubTapUIDKey: description.uuid.uuidString
            ]]
        ]

        status = AudioHardwareCreateAggregateDevice(aggDescription as CFDictionary, &aggregateID)
        guard status == noErr, aggregateID != kAudioObjectUnknown else {
            throw TapError.osStatus("AudioHardwareCreateAggregateDevice", status)
        }

        status = AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggregateID, nil) {
            [weak self] _, inInputData, _, _, _ in
            self?.handleInput(inInputData)
        }
        guard status == noErr, let ioProcID else {
            throw TapError.osStatus("AudioDeviceCreateIOProcIDWithBlock", status)
        }

        status = AudioDeviceStart(aggregateID, ioProcID)
        guard status == noErr else {
            throw TapError.osStatus("AudioDeviceStart", status)
        }
    }

    func stop() {
        if let ioProcID, aggregateID != kAudioObjectUnknown {
            AudioDeviceStop(aggregateID, ioProcID)
            AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
        }
        ioProcID = nil
        if aggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = kAudioObjectUnknown
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = kAudioObjectUnknown
        }
    }

    // MARK: - Capture control

    func beginCapture() {
        lock.lock()
        buffer.removeAll(keepingCapacity: true)
        isCapturing = true
        lock.unlock()
    }

    /// Stops accumulating and returns the interleaved float samples captured.
    func endCapture() -> [Float] {
        lock.lock()
        isCapturing = false
        let out = buffer
        buffer.removeAll(keepingCapacity: true)
        lock.unlock()
        return out
    }

    /// Peak level since the last call, in linear amplitude. Drives the UI meter.
    func readMeter() -> Float {
        lock.lock()
        let p = meterPeak
        meterPeak = 0
        lock.unlock()
        return p
    }

    // MARK: - Realtime callback

    private func handleInput(_ bufferList: UnsafePointer<AudioBufferList>) {
        let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: bufferList))
        guard let first = abl.first, let raw = first.mData else { return }

        // A stereo mixdown tap delivers one interleaved buffer.
        let frameBytes = Int(first.mDataByteSize)
        let sampleCount = frameBytes / MemoryLayout<Float>.size
        guard sampleCount > 0 else { return }
        let samples = raw.assumingMemoryBound(to: Float.self)

        var peak: Float = 0
        for i in 0..<sampleCount {
            let v = abs(samples[i])
            if v > peak { peak = v }
        }

        lock.lock()
        if peak > meterPeak { meterPeak = peak }
        if isCapturing {
            buffer.append(contentsOf: UnsafeBufferPointer(start: samples, count: sampleCount))
        }
        lock.unlock()
    }

    // MARK: - Helpers

    private func tapStreamFormat() -> AVAudioFormat? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &asbd) == noErr else { return nil }
        return AVAudioFormat(streamDescription: &asbd)
    }

    private static func defaultOutputDeviceUID() -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID) == noErr else { return nil }
        return deviceID.value(kAudioDevicePropertyDeviceUID)
    }
}

// MARK: - Small typed property accessors

extension AudioObjectID {
    func value<T>(_ selector: AudioObjectPropertySelector) -> T? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(self, &address, 0, nil, &size) == noErr, size > 0 else { return nil }

        if T.self == String.self {
            var cf: CFString? = nil
            var s = UInt32(MemoryLayout<CFString?>.size)
            guard withUnsafeMutablePointer(to: &cf, {
                AudioObjectGetPropertyData(self, &address, 0, nil, &s, $0)
            }) == noErr else { return nil }
            return cf as String? as? T
        }

        let mem = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<T>.alignment)
        defer { mem.deallocate() }
        guard AudioObjectGetPropertyData(self, &address, 0, nil, &size, mem) == noErr else { return nil }
        return mem.assumingMemoryBound(to: T.self).pointee
    }
}
