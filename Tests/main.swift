import Foundation

// Verification harness for the parts that are easy to get silently wrong:
// filename syntax, switch points, and the WAV encoder.

var failures = 0
func check(_ label: String, _ actual: String, _ expected: String) {
    let ok = actual == expected
    if !ok { failures += 1 }
    print("\(ok ? "PASS" : "FAIL")  \(label)\n        got      \(actual)\n        expected \(expected)")
}

@MainActor
func run() {
    print("=== disting NT octave convention (manual: MIDI 48 = C3) ===")
    check("MIDI 48", Music.fileNoteName(48, target: .distingNT), "C3")
    check("MIDI 60", Music.fileNoteName(60, target: .distingNT), "C4")
    check("MIDI 45", Music.fileNoteName(45, target: .distingNT), "A2")
    check("MIDI 61 uses sharps", Music.fileNoteName(61, target: .distingNT), "C#4")
    print("\n=== Ableton convention (MIDI 60 = C3) ===")
    check("MIDI 60", Music.fileNoteName(60, target: .ableton), "C3")

    print("\n=== switch points ===")
    // Gap <= 3: higher sample covers the whole gap.
    check("gap 3", "\(Exporter.switchPoint(previousRoot: 36, root: 39))", "37")
    check("gap 1", "\(Exporter.switchPoint(previousRoot: 60, root: 61))", "61")
    // Gap > 3: split down the middle.
    check("gap 12", "\(Exporter.switchPoint(previousRoot: 36, root: 48))", "43")
    check("gap 4", "\(Exporter.switchPoint(previousRoot: 36, root: 40))", "39")

    print("\n=== filenames ===")
    let r = Recorder()
    var s = RecordSettings()
    s.instrumentName = "My Piano"
    s.target = .distingNT
    s.lowNote = 36
    s.highNote = 48
    s.density = .minorThird

    let notes = s.notes
    var sw: [Int: Int] = [:]
    for (i, n) in notes.enumerated() {
        sw[n] = i == 0 ? 0 : Exporter.switchPoint(previousRoot: notes[i - 1], root: n)
    }
    check("notes sampled", notes.map(String.init).joined(separator: ","), "36,39,42,45,48")

    check("lowest note (no _SW)",
          r.sampleFilename(note: 36, velocity: 100, switchPoints: sw, settings: s),
          "My-Piano_C2.wav")
    check("second note",
          r.sampleFilename(note: 39, velocity: 100, switchPoints: sw, settings: s),
          "My-Piano_D#2_SW37.wav")
    check("top note",
          r.sampleFilename(note: 48, velocity: 100, switchPoints: sw, settings: s),
          "My-Piano_C3_SW46.wav")

    s.velocities = [40, 80, 120]
    check("velocity layer 1 = softest",
          r.sampleFilename(note: 39, velocity: 40, switchPoints: sw, settings: s),
          "My-Piano_D#2_SW37_V1.wav")
    check("velocity layer 3 = loudest",
          r.sampleFilename(note: 39, velocity: 120, switchPoints: sw, settings: s),
          "My-Piano_D#2_SW37_V3.wav")

    print("\n=== WAV encoder ===")
    let sr = 48000.0
    let frames = Int(sr * 0.5)
    var stereo = [Float](repeating: 0, count: frames * 2)
    for f in 0..<frames {
        let v = Float(sin(2.0 * Double.pi * 440.0 * Double(f) / sr)) * 0.5
        stereo[f * 2] = v
        stereo[f * 2 + 1] = v
    }
    let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("mstest", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    for depth in BitDepth.allCases {
        let url = dir.appendingPathComponent("tone_\(depth.bits).wav")
        do {
            try AudioUtil.writeWAV(stereo, channels: 2, sampleRate: sr, bitDepth: depth, to: url)
            print("wrote \(url.path)")
        } catch {
            print("FAIL  writeWAV \(depth.rawValue): \(error)")
            failures += 1
        }
    }

    print("\n=== trimming ===")
    // 0.2s of silence, then the tone: the attack should be found near frame 9600.
    var padded = [Float](repeating: 0, count: Int(sr * 0.2) * 2)
    padded.append(contentsOf: stereo)
    if let start = AudioUtil.attackFrame(interleaved: padded, channels: 2, sampleRate: sr) {
        let expected = Int(sr * 0.2) - Int(0.005 * sr)
        let ok = abs(start - expected) < 100
        if !ok { failures += 1 }
        print("\(ok ? "PASS" : "FAIL")  attack found at frame \(start), expected ~\(expected)")
    } else {
        print("FAIL  attack not found"); failures += 1
    }
    print("PASS  mono detection: \(AudioUtil.isEffectivelyMono(stereo, channels: 2) ? "detected mono" : "FAILED")")
    if !AudioUtil.isEffectivelyMono(stereo, channels: 2) { failures += 1 }

    print("\n\(failures == 0 ? "ALL PASSED" : "\(failures) FAILURE(S)")")
    exit(failures == 0 ? 0 : 1)
}

MainActor.assumeIsolated { run() }
