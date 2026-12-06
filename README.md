# Multisampler

A small Mac app that turns any instrument playing in Ableton Live (a hardware synth on an input track, or a plugin) into a multisampled instrument.

It plays notes into Live through its own virtual MIDI port (**Multisampler Out**), records Live's audio output directly, and exports the takes as key and velocity zones with mapping files samplers can read. No Max for Live and no audio routing.

## Build

Needs macOS 14.2+ on Apple Silicon and the Xcode command line tools.

```bash
bash build.sh
```

The app lands in `build/Multisampler.app`.

## Use

1. In Live: *Preferences → Link, Tempo & MIDI*, turn on **Track** for `Multisampler Out`, then set your instrument track's **MIDI From** to it.
2. Open Multisampler and pick Live as the audio source (macOS asks for audio-capture permission the first time).
3. Choose what to sample (sample density, velocity layers, bit depth, which sampler to name the files for: Ableton Sampler or Disting NT) and an output folder.
4. Press **Record Multisample**. When it's done, **Reveal in Finder** shows the WAVs and the `.sfz` mapping.
