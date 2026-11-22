import Foundation
import SwiftUI
import AVFoundation

@MainActor
final class Recorder: ObservableObject {

    enum State: Equatable {
        case idle
        case running
        case finishing
        case done(folder: URL, files: Int)
        case failed(String)
    }

    @Published var state: State = .idle
    @Published var settings = RecordSettings()
    /// Whether Ableton Live is running and tappable right now. Display only —
    /// the process is always resolved fresh at the moment recording starts.
    @Published var abletonRunning = false
    @Published var log: [String] = []
    @Published var level: Float = 0

    @Published var completedTakes = 0
    @Published var currentLabel = ""
    @Published var silentTakes = 0

    var totalTakes: Int { settings.takeCount }
    var progress: Double {
        totalTakes == 0 ? 0 : Double(completedTakes) / Double(totalTakes)
    }

    private let midi = MIDIEngine()
    private var tap: ProcessTap?
    private var worker: Thread?
    private let cancelFlag = AtomicFlag()
    private var meterTimer: Timer?

    var midiPortName: String { MIDIEngine.portName }
    var midiReady: Bool { midi.isReady }

    init() {
        refreshAbleton()
    }

    // MARK: - Setup

    /// Polls whether Live is up, purely so the UI can show it. Cheap enough to call on a timer.
    func refreshAbleton() {
        abletonRunning = ProcessTap.findAbleton() != nil
    }

    func requestMicrophoneAccess() async -> Bool {
        // Process taps are gated by the same TCC permission as microphone capture.
        await AVCaptureDevice.requestAccess(for: .audio)
    }

    private func note(_ message: String) {
        log.append(message)
        if log.count > 500 { log.removeFirst(log.count - 500) }
    }

    // MARK: - Run

    func start() {
        // Only an in-flight run should block a restart. Previously this required
        // `.idle`, so after the first run the state stayed `.done`/`.failed` and the
        // Record button silently did nothing until the app was relaunched.
        switch state {
        case .running, .finishing: return
        case .idle, .done, .failed: break
        }

        // A previous run that failed part-way through tap setup can leave a tap and a
        // private aggregate device alive in CoreAudio. Clear it before making another.
        tap?.stop()
        tap = nil

        guard midi.isReady else {
            state = .failed("Couldn't create the virtual MIDI port.")
            return
        }
        // Resolved fresh every run: AudioObjectIDs are not stable across Live restarts,
        // so a value cached at launch can point at a process that no longer exists.
        guard let process = ProcessTap.findAbleton() else {
            abletonRunning = false
            state = .failed(TapError.noProcess.localizedDescription)
            return
        }
        abletonRunning = true
        guard !settings.notes.isEmpty, !settings.velocities.isEmpty else {
            state = .failed("Nothing to record — check the note range.")
            return
        }

        let folder: URL
        do {
            folder = try makeOutputFolder()
        } catch {
            state = .failed("Couldn't create the output folder: \(error.localizedDescription)")
            return
        }

        let tap = ProcessTap()
        do {
            try tap.start(process: process)
        } catch {
            // start() may have created the tap and/or aggregate before throwing;
            // without this they leak and poison the next attempt.
            tap.stop()
            state = .failed(error.localizedDescription)
            return
        }
        self.tap = tap

        guard let format = tap.format else {
            state = .failed("Couldn't read the tap's audio format.")
            tap.stop()
            return
        }

        cancelFlag.value = false
        completedTakes = 0
        silentTakes = 0
        log.removeAll()
        state = .running
        note("Recording \(settings.takeCount) takes from \(process.name) at \(Int(format.sampleRate)) Hz.")
        note("Output → \(folder.path)")

        startMeter()

        let snapshot = settings
        let midi = self.midi
        let flag = self.cancelFlag
        let thread = Thread { [weak self] in
            self?.runSequenceOffMain(settings: snapshot, folder: folder, tap: tap,
                                     format: format, midi: midi, cancel: flag)
        }
        thread.qualityOfService = .userInitiated
        thread.name = "Multisampler Sequencer"
        worker = thread
        thread.start()
    }

    func cancel() {
        guard case .running = state else { return }
        cancelFlag.value = true
        state = .finishing
        note("Stopping…")
    }

    private func startMeter() {
        meterTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let tap = self.tap else { return }
                let peak = tap.readMeter()
                // Fast attack, slow decay, so short transients stay visible.
                self.level = peak > self.level ? peak : self.level * 0.82
            }
        }
    }

    private func stopMeter() {
        meterTimer?.invalidate()
        meterTimer = nil
        level = 0
    }

    private func makeOutputFolder() throws -> URL {
        let base = settings.outputFolder
            ?? FileManager.default.urls(for: .musicDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        let safeName = settings.instrumentName
            .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " -_")).inverted)
            .joined()
            .trimmingCharacters(in: .whitespaces)
        let name = safeName.isEmpty ? "Multisample" : safeName

        var folder = base.appendingPathComponent("\(name) Multisample", isDirectory: true)
        var suffix = 2
        while FileManager.default.fileExists(atPath: folder.path) {
            folder = base.appendingPathComponent("\(name) Multisample \(suffix)", isDirectory: true)
            suffix += 1
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // The inner folder holds nothing but WAVs, so it can be dropped straight onto
        // the disting NT's card without the module's scanner meeting stray files.
        try FileManager.default.createDirectory(
            at: folder.appendingPathComponent(sanitize(settings.instrumentName), isDirectory: true),
            withIntermediateDirectories: true)
        return folder
    }

    // MARK: - Sequencer (background thread)

    private nonisolated func runSequenceOffMain(settings: RecordSettings, folder: URL,
                                                tap: ProcessTap, format: AVAudioFormat,
                                                midi: MIDIEngine, cancel: AtomicFlag) {
        let sampleRate = format.sampleRate
        let tapChannels = Int(format.channelCount)
        let channel = UInt8(max(1, min(16, settings.midiChannel)) - 1)
        let sampleFolderName = sanitize(settings.instrumentName)
        let samplesDir = folder.appendingPathComponent(sampleFolderName, isDirectory: true)

        // Switch points depend only on the note list, which is fixed before recording.
        let noteList = settings.notes
        var switchPoints: [Int: Int] = [:]
        for (i, n) in noteList.enumerated() {
            switchPoints[n] = i == 0 ? 0 : Exporter.switchPoint(previousRoot: noteList[i - 1], root: n)
        }

        var written: [SampleZone] = []
        var forceMono: Bool? = nil
        var failure: String? = nil

        outer: for note in settings.notes {
            for velocity in settings.velocities {
                if cancel.value { break outer }

                let label = "\(Music.noteName(note)) · vel \(velocity)"
                Task { @MainActor in self.currentLabel = label }

                tap.beginCapture()
                Thread.sleep(forTimeInterval: 0.20)               // pre-roll for plugin latency

                midi.noteOn(UInt8(note), velocity: UInt8(velocity), channel: channel)
                if !sleepInterruptibly(settings.noteLength, cancel) {
                    midi.noteOff(UInt8(note), channel: channel)
                    break outer
                }

                midi.noteOff(UInt8(note), channel: channel)
                if !sleepInterruptibly(settings.releaseTail, cancel) { break outer }

                var samples = tap.endCapture()

                guard !samples.isEmpty else {
                    Task { @MainActor in
                        self.silentTakes += 1
                        self.note("⚠︎ \(label): no audio reached the tap.")
                        self.completedTakes += 1
                    }
                    continue
                }

                // Trim to the musical content and fade the tail so loops/zones don't click.
                if settings.trimSilence {
                    if let start = AudioUtil.attackFrame(interleaved: samples, channels: tapChannels,
                                                         sampleRate: sampleRate) {
                        let end = AudioUtil.releaseFrame(interleaved: samples, channels: tapChannels,
                                                         sampleRate: sampleRate)
                        samples = AudioUtil.trim(samples, channels: tapChannels, sampleRate: sampleRate,
                                                 start: start, end: end)
                    } else {
                        Task { @MainActor in
                            self.silentTakes += 1
                            self.note("⚠︎ \(label): silent — is the track's Monitor set to In and the MIDI port enabled?")
                            self.completedTakes += 1
                        }
                        continue
                    }
                }

                // Decide mono/stereo once, from the first real take, so the set is consistent.
                if forceMono == nil {
                    forceMono = AudioUtil.isEffectivelyMono(samples, channels: tapChannels)
                }
                var outChannels = tapChannels
                if forceMono == true, tapChannels == 2 {
                    samples = AudioUtil.downmixToMono(samples, channels: tapChannels)
                    outChannels = 1
                }

                let filename = sampleFilename(note: note, velocity: velocity,
                                              switchPoints: switchPoints, settings: settings)
                let url = samplesDir.appendingPathComponent(filename)

                do {
                    try AudioUtil.writeWAV(samples, channels: outChannels, sampleRate: sampleRate,
                                           bitDepth: settings.bitDepth, to: url)
                } catch {
                    failure = "Couldn't write \(filename): \(error.localizedDescription)"
                    break outer
                }

                let seconds = Double(samples.count / outChannels) / sampleRate
                let peakDB = 20 * log10(max(AudioUtil.peak(samples), 1e-6))
                written.append(SampleZone(rootNote: note, velocity: velocity,
                                          filename: "\(sampleFolderName)/\(filename)", seconds: seconds))

                Task { @MainActor in
                    self.note(String(format: "✓ %@  %.2fs  peak %.1f dB", label, seconds, peakDB))
                    self.completedTakes += 1
                }

                if !sleepInterruptibly(settings.gap, cancel) { break outer }
            }
        }

        midi.panic()
        tap.stop()

        // Assign zone ranges and write the sampler mapping files.
        var exportError: String? = nil
        if !written.isEmpty {
            do {
                try Exporter.write(zones: written, settings: settings, folder: folder)
            } catch {
                exportError = "Samples saved, but the mapping files failed: \(error.localizedDescription)"
            }
        }

        let count = written.count
        Task { @MainActor in
            self.stopMeter()
            self.tap = nil
            self.currentLabel = ""
            if let failure {
                self.state = .failed(failure)
            } else if count == 0 {
                self.state = .failed("No audio was captured. In Live: enable the \"\(MIDIEngine.portName)\" input under Link/Tempo/MIDI (Track column), set the instrument track's \"MIDI From\" to it, and set its Monitor to In.")
            } else {
                if let exportError { self.note("⚠︎ " + exportError) }
                self.note("Done — \(count) samples.")
                self.state = .done(folder: folder, files: count)
            }
        }
    }

    /// Sleeps in short slices so Stop responds promptly. Returns false if cancelled.
    private nonisolated func sleepInterruptibly(_ seconds: Double, _ cancel: AtomicFlag) -> Bool {
        let slice = 0.05
        var remaining = seconds
        while remaining > 0 {
            if cancel.value { return false }
            let t = min(slice, remaining)
            Thread.sleep(forTimeInterval: t)
            remaining -= t
        }
        return !cancel.value
    }

    /// disting NT:  Piano_C4_SW58_V2.wav
    ///   `_<note name>` sets the natural pitch, `_SW<midi>` the lowest note that uses
    ///   this file, `_V<n>` the velocity layer (lowest number = lowest velocity).
    /// Ableton:      Piano_C3_v100.wav
    ///   Live reads the note name out of the filename to set the zone's root key.
    nonisolated func sampleFilename(note: Int, velocity: Int,
                                            switchPoints: [Int: Int],
                                            settings: RecordSettings) -> String {
        let base = sanitize(settings.instrumentName)
        let noteName = Music.fileNoteName(note, target: settings.target)

        switch settings.target {
        case .distingNT:
            var name = "\(base)_\(noteName)"
            if let sw = switchPoints[note], sw > 0 { name += "_SW\(sw)" }
            if settings.velocities.count > 1,
               let index = settings.velocities.sorted().firstIndex(of: velocity) {
                name += "_V\(index + 1)"
            }
            return name + ".wav"

        case .ableton:
            let velSuffix = settings.velocities.count > 1 ? "_v\(velocity)" : ""
            return "\(base)_\(noteName)\(velSuffix).wav"
        }
    }

    nonisolated func sanitize(_ s: String) -> String {
        let cleaned = s.components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_")).inverted)
            .joined(separator: "-")
        return cleaned.isEmpty ? "Instrument" : cleaned
    }
}

struct SampleZone {
    var rootNote: Int
    var velocity: Int
    var filename: String
    var seconds: Double
}
