import Foundation

/// Turns the recorded takes into a playable instrument: key/velocity zones plus the
/// mapping files samplers can read.
enum Exporter {

    struct MappedZone {
        var zone: SampleZone
        var loKey: Int
        var hiKey: Int
        var loVel: Int
        var hiVel: Int
    }

    static func write(zones: [SampleZone], settings: RecordSettings, folder: URL) throws {
        let mapped = map(zones: zones, velocities: settings.velocities.sorted())
        let name = settings.instrumentName.isEmpty ? "Multisample" : settings.instrumentName

        // The .sfz sits beside the sample folder, not inside it, so the folder stays
        // pure WAVs for the disting NT.
        try sfz(mapped, name: name)
            .write(to: folder.appendingPathComponent("\(fileSafe(name)).sfz"),
                   atomically: true, encoding: .utf8)

        try readme(mapped, settings: settings)
            .write(to: folder.appendingPathComponent("HOW TO LOAD.txt"),
                   atomically: true, encoding: .utf8)
    }

    // MARK: - Zone mapping

    /// Mirrors the disting NT's own automatic switch-point rule, so the SFZ and the
    /// module agree on where zones change:
    ///
    ///   "If the gap between neighbouring samples is at most 3 semitones, the switch is
    ///    set so that the higher pitched sample is used over that range, while for larger
    ///    gaps, the lower sample is pitched up over half the remaining range."
    ///
    /// So a close-spaced set only ever pitches samples *down* — which is the flattering
    /// direction — and wide-spaced sets split down the middle instead of stretching one
    /// sample a long way.
    static func switchPoint(previousRoot: Int, root: Int) -> Int {
        let gap = root - previousRoot
        guard gap > 3 else { return previousRoot + 1 }
        return previousRoot + gap / 2 + 1
    }

    /// Key ranges split by `switchPoint`. Velocity layers split evenly.
    static func map(zones: [SampleZone], velocities: [Int]) -> [MappedZone] {
        var result: [MappedZone] = []
        let layers = velocities.isEmpty ? [100] : velocities

        for (layerIndex, velocity) in layers.enumerated() {
            let loVel = layerIndex == 0 ? 1 : (127 * layerIndex / layers.count) + 1
            let hiVel = layerIndex == layers.count - 1 ? 127 : (127 * (layerIndex + 1) / layers.count)

            let inLayer = zones.filter { $0.velocity == velocity }.sorted { $0.rootNote < $1.rootNote }
            for (i, z) in inLayer.enumerated() {
                let loKey = i == 0 ? 0 : switchPoint(previousRoot: inLayer[i - 1].rootNote,
                                                     root: z.rootNote)
                let hiKey = i == inLayer.count - 1
                    ? 127
                    : switchPoint(previousRoot: z.rootNote, root: inLayer[i + 1].rootNote) - 1
                result.append(MappedZone(zone: z, loKey: loKey, hiKey: hiKey, loVel: loVel, hiVel: hiVel))
            }
        }
        return result
    }

    // MARK: - SFZ

    private static func sfz(_ zones: [MappedZone], name: String) -> String {
        let folderName = zones.first.map { $0.zone.filename.components(separatedBy: "/").first ?? "" } ?? ""

        var out = """
        // \(name)
        // Recorded with Multisampler.

        <control>
        default_path=\(folderName)/

        <global>
        ampeg_attack=0.001
        ampeg_release=0.4


        """

        var lastVelRange: String? = nil
        for m in zones {
            let velRange = "\(m.loVel)-\(m.hiVel)"
            if velRange != lastVelRange {
                out += "<group> lovel=\(m.loVel) hivel=\(m.hiVel)\n"
                lastVelRange = velRange
            }
            let file = m.zone.filename.components(separatedBy: "/").last ?? m.zone.filename
            out += "<region> sample=\(file)"
            out += " lokey=\(m.loKey) hikey=\(m.hiKey) pitch_keycenter=\(m.zone.rootNote)\n"
        }
        return out
    }

    // MARK: - Instructions

    private static func readme(_ zones: [MappedZone], settings: RecordSettings) -> String {
        let noteNames = settings.notes.map { Music.fileNoteName($0, target: settings.target) }
        let range = "\(noteNames.first ?? "?") – \(noteNames.last ?? "?")"
        let folderName = zones.first.map { $0.zone.filename.components(separatedBy: "/").first ?? "" } ?? ""

        let loading: String
        switch settings.target {
        case .distingNT:
            loading = """
            LOAD ON THE DISTING NT
            ----------------------------------------------------------------
            1. Put the MicroSD card in this Mac.
            2. Copy the folder "\(folderName)" onto the card, alongside the
               sample folders already there — match wherever the module's
               own multisample folders live.
            3. Put the card back in the module and power up. If the module
               is already on, run the sample-scan from the settings menu —
               and don't power off mid-scan, it writes to the card.
            4. Load a multisample algorithm and pick "\(folderName)" as
               its folder.

            The folder holds nothing but WAVs, so it can go straight on
            the card with no tidying up.

            The filenames carry the mapping, so there's nothing to set up
            by hand:

              _<note>   the note the sample was actually recorded at
              _SW<n>    the lowest MIDI note that should use this file
            \(settings.velocities.count > 1 ? "  _V<n>     velocity layer, 1 = softest\n" : "")
            Note names use the NT's octave numbering, where MIDI 60 is C4.
            That is one octave higher than Ableton labels the same key —
            the sounds line up, only the names differ.

            The _SW values follow the same rule the NT uses when it works
            switch points out for itself: gaps of 3 semitones or less are
            covered by the higher sample, wider gaps split down the middle.
            """
        case .ableton:
            loading = """
            LOAD INTO ABLETON SAMPLER
            ----------------------------------------------------------------
            1. Drop a Sampler onto a MIDI track.
            2. Open its "Zone" tab (top-left of the device).
            3. Drag the "\(folderName)" folder from Finder into the zone list.
            4. Live reads the note name from each filename and lays the
               zones out automatically.
            \(settings.velocities.count > 1 ? "\nFor the velocity layers, switch the zone editor to \"Vel\"\nand set the boundaries — Live can't infer those from names.\n" : "")
            Save it with the Sampler's disk icon to keep it in your User
            Library.
            """
        }

        return """
        \(settings.instrumentName)
        ================================================================

        \(zones.count) samples · \(range) · every \(settings.density.step) semitone(s)
        Velocity layers: \(settings.velocities.map(String.init).joined(separator: ", "))
        Format: \(settings.bitDepth.rawValue) WAV
        Named for: \(settings.target.rawValue)


        \(loading)


        LOAD ANYWHERE ELSE
        ----------------------------------------------------------------
        The .sfz file carries the full mapping — key ranges, root keys and
        velocity splits — for Sforzando, TAL-Sampler, Bitwig, Falcon,
        Kontakt (via import) and others.


        FOLDER
        ----------------------------------------------------------------
        \(folderName)/\(String(repeating: " ", count: max(1, 18 - folderName.count - 1)))the WAV files — this is the folder to copy
        *.sfz              the mapping, for other samplers
        HOW TO LOAD.txt    this file
        """
    }

    private static func fileSafe(_ s: String) -> String {
        let cleaned = s.components(
            separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_ ")).inverted
        ).joined()
        return cleaned.trimmingCharacters(in: .whitespaces).isEmpty ? "Instrument" : cleaned
    }
}
