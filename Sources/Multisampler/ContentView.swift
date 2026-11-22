import SwiftUI
import AppKit

struct ContentView: View {
    @EnvironmentObject var recorder: Recorder

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    SourceSection()
                    Divider()
                    RangeSection()
                    Divider()
                    TimingSection()
                    Divider()
                    OutputSection()
                }
                .padding(24)
            }
            Divider()
            TransportBar()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Source

private struct SourceSection: View {
    @EnvironmentObject var recorder: Recorder

    var body: some View {
        Section2("Source") {
            HStack(spacing: 8) {
                Image(systemName: recorder.abletonRunning ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(recorder.abletonRunning ? .green : .orange)
                Text(recorder.abletonRunning
                     ? "Recording from Ableton Live."
                     : "Ableton Live isn’t running.")
                .font(.callout)
            }

            HStack(spacing: 8) {
                Image(systemName: recorder.midiReady ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(recorder.midiReady ? .green : .orange)
                Text(recorder.midiReady
                     ? "MIDI port “\(recorder.midiPortName)” is live."
                     : "Couldn't open the MIDI port.")
                .font(.callout)
            }

            DisclosureGroup("One-time setup in Live") {
                VStack(alignment: .leading, spacing: 6) {
                    Step(1, "Live → Settings → Link, Tempo & MIDI.")
                    Step(2, "Find the input “\(recorder.midiPortName)” and switch its **Track** column On.")
                    Step(3, "On your instrument track, set **MIDI From** to “\(recorder.midiPortName)”.")
                    Step(4, "Set that track's **Monitor** to **In**. (Not *Auto* — Auto only passes input while the track is armed.)")
                    Text("Live only needs this once per Set. Nothing else — no Max for Live, no audio routing.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)
                }
                .padding(.top, 8)
            }
            .font(.callout)
        }
        .task {
            // Keeps the status honest if Live is launched or quit while this window is open.
            while !Task.isCancelled {
                await MainActor.run { recorder.refreshAbleton() }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
}

private struct Step: View {
    let n: Int
    let text: String
    init(_ n: Int, _ text: String) { self.n = n; self.text = text }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(n).").monospacedDigit().foregroundStyle(.secondary)
            Text(.init(text))
        }
        .font(.callout)
    }
}

// MARK: - Range

private struct RangeSection: View {
    @EnvironmentObject var recorder: Recorder

    var body: some View {
        Section2("What to sample") {
            VStack(alignment: .leading, spacing: 4) {
                Picker("Name files for", selection: $recorder.settings.target) {
                    ForEach(SamplerTarget.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                Text(recorder.settings.target.blurb)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            TextField("Instrument name", text: $recorder.settings.instrumentName)

            HStack(spacing: 16) {
                NoteField(label: "Lowest note", note: $recorder.settings.lowNote)
                NoteField(label: "Highest note", note: $recorder.settings.highNote)
            }

            Picker("Sample density", selection: $recorder.settings.density) {
                ForEach(SampleDensity.allCases) { Text($0.label).tag($0) }
            }

            VelocityEditor()

            Text("\(recorder.settings.takeCount) samples · about \(recorder.settings.estimatedDuration) to record")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }
}

private struct NoteField: View {
    let label: String
    @Binding var note: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 6) {
                Text(Music.noteName(note))
                    .frame(width: 44, alignment: .leading)
                    .monospaced()
                Stepper("", value: $note, in: 0...127).labelsHidden()
            }
        }
    }
}

private struct VelocityEditor: View {
    @EnvironmentObject var recorder: Recorder

    private var layerCount: Binding<Int> {
        Binding(
            get: { recorder.settings.velocities.count },
            set: { recorder.settings.velocities = Self.defaultLayers($0) }
        )
    }

    /// Evenly spaced layers biased toward the top of the range, which is where most
    /// instruments actually change timbre.
    static func defaultLayers(_ count: Int) -> [Int] {
        switch count {
        case 1: return [100]
        case 2: return [60, 110]
        case 3: return [45, 85, 120]
        case 4: return [35, 65, 95, 122]
        default: return [100]
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Velocity layers", selection: layerCount) {
                ForEach(1...4, id: \.self) { Text($0 == 1 ? "1 (single)" : "\($0)").tag($0) }
            }
            if recorder.settings.velocities.count > 1 {
                Text("Recording at velocity \(recorder.settings.velocities.map(String.init).joined(separator: ", ")).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Timing

private struct TimingSection: View {
    @EnvironmentObject var recorder: Recorder

    var body: some View {
        Section2("Timing") {
            Slider2(label: "Note length", value: $recorder.settings.noteLength,
                    range: 0.2...20, unit: "s",
                    hint: "How long the key is held down.")
            Slider2(label: "Release tail", value: $recorder.settings.releaseTail,
                    range: 0...15, unit: "s",
                    hint: "Recorded after the key lifts — long enough for the sound to die away.")
            Slider2(label: "Gap between takes", value: $recorder.settings.gap,
                    range: 0...5, unit: "s",
                    hint: "Lets reverbs and delays clear before the next note.")
        }
    }
}

private struct Slider2: View {
    let label: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let unit: String
    let hint: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(label)
                Spacer()
                Text(String(format: "%.1f %@", value, unit))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Slider(value: $value, in: range)
            Text(hint).font(.caption).foregroundStyle(.secondary)
        }
    }
}

// MARK: - Output

private struct OutputSection: View {
    @EnvironmentObject var recorder: Recorder

    var body: some View {
        Section2("Output") {
            Picker("Bit depth", selection: $recorder.settings.bitDepth) {
                ForEach(BitDepth.allCases) { Text($0.rawValue).tag($0) }
            }
            Toggle("Trim silence and fade tails", isOn: $recorder.settings.trimSilence)

            HStack {
                Text(recorder.settings.outputFolder?.path
                     ?? FileManager.default.urls(for: .musicDirectory, in: .userDomainMask).first?.path
                     ?? "~/Music")
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.head)
                Spacer()
                Button("Choose…") { chooseFolder() }
            }
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Use Folder"
        if panel.runModal() == .OK {
            recorder.settings.outputFolder = panel.url
        }
    }
}

// MARK: - Transport

private struct TransportBar: View {
    @EnvironmentObject var recorder: Recorder
    @State private var showLog = false

    var body: some View {
        VStack(spacing: 12) {
            if showLog || isBusy {
                LogView()
            }

            HStack(spacing: 14) {
                LevelMeter(level: recorder.level)
                    .frame(width: 90, height: 8)

                VStack(alignment: .leading, spacing: 3) {
                    Text(statusText).font(.callout).lineLimit(2)
                    if isBusy {
                        ProgressView(value: recorder.progress)
                            .progressViewStyle(.linear)
                    }
                }

                Spacer(minLength: 8)

                if case .done(let folder, _) = recorder.state {
                    Button("Reveal in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([folder])
                    }
                }

                Button {
                    showLog.toggle()
                } label: {
                    Image(systemName: "list.bullet.rectangle")
                }
                .help("Show the recording log")

                if isBusy {
                    Button("Stop", role: .destructive) { recorder.cancel() }
                        .keyboardShortcut(".", modifiers: .command)
                } else {
                    Button("Record Multisample") { recorder.start() }
                        .keyboardShortcut(.return, modifiers: [])
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(16)
    }

    private var isBusy: Bool {
        recorder.state == .running || recorder.state == .finishing
    }

    private var statusText: String {
        switch recorder.state {
        case .idle:
            return "Ready — \(recorder.settings.takeCount) takes queued."
        case .running:
            let label = recorder.currentLabel.isEmpty ? "" : "  ·  \(recorder.currentLabel)"
            return "Recording \(recorder.completedTakes + 1) of \(recorder.totalTakes)\(label)"
        case .finishing:
            return "Finishing up…"
        case .done(_, let files):
            let warn = recorder.silentTakes > 0 ? "  ·  \(recorder.silentTakes) silent" : ""
            return "Done — \(files) samples written.\(warn)"
        case .failed(let message):
            return message
        }
    }
}

private struct LevelMeter: View {
    let level: Float

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule()
                    .fill(level > 0.98 ? Color.red : Color.green)
                    .frame(width: geo.size.width * CGFloat(min(1, scaled)))
            }
        }
    }

    /// dB-ish scaling so quiet signals are still visible.
    private var scaled: Float {
        guard level > 0.0001 else { return 0 }
        let db = 20 * log10(level)
        return max(0, (db + 60) / 60)
    }
}

private struct LogView: View {
    @EnvironmentObject var recorder: Recorder

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(recorder.log.enumerated()), id: \.offset) { i, line in
                        Text(line)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(line.hasPrefix("⚠︎") ? .orange : .secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(i)
                    }
                }
                .padding(8)
            }
            .frame(height: 130)
            .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 6))
            .onChange(of: recorder.log.count) { _, count in
                withAnimation { proxy.scrollTo(count - 1, anchor: .bottom) }
            }
        }
    }
}

// MARK: - Layout helper

private struct Section2<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.headline)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
