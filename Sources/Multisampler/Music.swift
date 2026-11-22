import Foundation

/// Which sampler the exported folder is aimed at. This is not cosmetic: the two
/// disagree about octave numbering by a full octave, so the same MIDI note is
/// written "C3" for Live and "C4" for the disting NT.
enum SamplerTarget: String, CaseIterable, Identifiable {
    case distingNT = "Disting NT"
    case ableton = "Ableton Sampler"

    var id: String { rawValue }

    /// Octave number of MIDI note 0.
    /// disting NT: MIDI 48 = C3 (so MIDI 60 = C4), per the manual's note on
    /// automatic 'natural' values. Live: MIDI 60 = C3.
    var octaveOfMIDIZero: Int { self == .distingNT ? -1 : -2 }

    var blurb: String {
        switch self {
        case .distingNT:
            return "Files named for the disting NT multisample algorithm, with explicit switch points. Drop the folder on the card."
        case .ableton:
            return "Files named for Live's root-key detection. Drag the folder into Sampler's Zone view."
        }
    }
}

enum Music {
    static let names = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]

    /// Display name, using Ableton Live's convention (MIDI 60 = C3), since the UI
    /// is describing what you'll play in Live.
    static func noteName(_ midi: Int) -> String {
        name(midi, octaveOfMIDIZero: -2)
    }

    static func name(_ midi: Int, octaveOfMIDIZero: Int) -> String {
        let octave = midi / 12 + octaveOfMIDIZero
        return "\(names[midi % 12])\(octave)"
    }

    /// The disting NT manual is explicit: "Use naturals and sharps ('#') only, not
    /// flats." '#' is legal in filenames on both FAT32 and APFS.
    static func fileNoteName(_ midi: Int, target: SamplerTarget) -> String {
        name(midi, octaveOfMIDIZero: target.octaveOfMIDIZero)
    }
}

/// How many samples get taken per octave.
enum SampleDensity: Int, CaseIterable, Identifiable {
    case everySemitone = 1
    case everyWholeTone = 2
    case minorThird = 3
    case majorThird = 4
    case tritone = 6
    case octave = 12

    var id: Int { rawValue }
    var step: Int { rawValue }
    var perOctave: Int { 12 / rawValue }

    var label: String {
        switch self {
        case .everySemitone: return "12 per octave — every semitone (largest, most accurate)"
        case .everyWholeTone: return "6 per octave — every whole tone"
        case .minorThird:     return "4 per octave — every minor 3rd (recommended)"
        case .majorThird:     return "3 per octave — every major 3rd"
        case .tritone:        return "2 per octave — every tritone"
        case .octave:         return "1 per octave (smallest, most stretching)"
        }
    }
}

struct RecordSettings {
    var target: SamplerTarget = .distingNT
    var instrumentName = "My Instrument"
    var lowNote = 36          // C1
    var highNote = 96         // C6
    var density: SampleDensity = .minorThird
    var velocities: [Int] = [100]
    var noteLength: Double = 3.0      // seconds the key is held
    var releaseTail: Double = 2.0     // seconds recorded after note-off
    var gap: Double = 0.3             // silence between takes
    var midiChannel: Int = 1
    var bitDepth: BitDepth = .int24
    var trimSilence = true
    var outputFolder: URL?

    /// The MIDI notes that will actually be sampled. Always includes the top note so the
    /// highest zone isn't stretched upward past the range you asked for.
    var notes: [Int] {
        guard highNote >= lowNote else { return [] }
        var result = Array(stride(from: lowNote, through: highNote, by: density.step))
        if result.last != highNote { result.append(highNote) }
        return result
    }

    var takeCount: Int { notes.count * max(1, velocities.count) }

    var estimatedSeconds: Double {
        Double(takeCount) * (noteLength + releaseTail + gap + 0.25)
    }

    var estimatedDuration: String {
        let total = Int(estimatedSeconds.rounded())
        let m = total / 60, s = total % 60
        return m > 0 ? "\(m)m \(s)s" : "\(s)s"
    }
}
