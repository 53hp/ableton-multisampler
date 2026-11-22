import Foundation

/// Post-processing and WAV encoding for captured samples.
enum AudioUtil {

    /// Finds the first frame whose amplitude exceeds `thresholdDB`, then backs off by
    /// `preRollMS` so the attack transient survives. Returns nil if the take is silent.
    static func attackFrame(interleaved: [Float], channels: Int, sampleRate: Double,
                            thresholdDB: Float = -60, preRollMS: Double = 5) -> Int? {
        let threshold = pow(10, thresholdDB / 20)
        let frames = interleaved.count / channels
        for f in 0..<frames {
            for c in 0..<channels where abs(interleaved[f * channels + c]) > threshold {
                let backoff = Int(preRollMS / 1000 * sampleRate)
                return max(0, f - backoff)
            }
        }
        return nil
    }

    /// Last frame above `thresholdDB`, plus a tail pad.
    static func releaseFrame(interleaved: [Float], channels: Int, sampleRate: Double,
                             thresholdDB: Float = -78, padMS: Double = 60) -> Int {
        let threshold = pow(10, thresholdDB / 20)
        let frames = interleaved.count / channels
        var last = 0
        for f in stride(from: frames - 1, through: 0, by: -1) {
            var loud = false
            for c in 0..<channels where abs(interleaved[f * channels + c]) > threshold { loud = true; break }
            if loud { last = f; break }
        }
        return min(frames, last + Int(padMS / 1000 * sampleRate))
    }

    /// Trims to [start, end), applies a short fade-out, and returns the result.
    static func trim(_ interleaved: [Float], channels: Int, sampleRate: Double,
                     start: Int, end: Int, fadeOutMS: Double = 20) -> [Float] {
        guard end > start else { return [] }
        var out = Array(interleaved[(start * channels)..<(min(end, interleaved.count / channels) * channels)])

        let fadeFrames = min(Int(fadeOutMS / 1000 * sampleRate), out.count / channels)
        if fadeFrames > 1 {
            let firstFadeFrame = out.count / channels - fadeFrames
            for i in 0..<fadeFrames {
                let gain = Float(1.0 - Double(i) / Double(fadeFrames - 1))
                let f = firstFadeFrame + i
                for c in 0..<channels { out[f * channels + c] *= gain }
            }
        }
        return out
    }

    static func peak(_ samples: [Float]) -> Float {
        var p: Float = 0
        for s in samples { let a = abs(s); if a > p { p = a } }
        return p
    }

    /// Detects a mono source arriving on a stereo tap, so we can save a real mono file.
    static func isEffectivelyMono(_ interleaved: [Float], channels: Int) -> Bool {
        guard channels == 2 else { return false }
        let frames = interleaved.count / 2
        var diff: Float = 0
        for f in stride(from: 0, to: frames, by: 7) {   // sparse scan is plenty
            diff = max(diff, abs(interleaved[f * 2] - interleaved[f * 2 + 1]))
            if diff > 0.0005 { return false }
        }
        return true
    }

    static func downmixToMono(_ interleaved: [Float], channels: Int) -> [Float] {
        let frames = interleaved.count / channels
        var out = [Float](repeating: 0, count: frames)
        for f in 0..<frames { out[f] = interleaved[f * channels] }
        return out
    }

    // MARK: - WAV

    /// Writes a RIFF/WAVE file. 24-bit PCM is the sampler standard; 32-bit float and
    /// 16-bit are offered for size/archival preferences.
    static func writeWAV(_ interleaved: [Float], channels: Int, sampleRate: Double,
                         bitDepth: BitDepth, to url: URL) throws {
        var data = Data()

        let bytesPerSample = bitDepth.bytesPerSample
        let dataByteCount = interleaved.count * bytesPerSample
        let isFloat = (bitDepth == .float32)
        let blockAlign = channels * bytesPerSample
        // Files over 4 GB can't be represented; takes are seconds long so this is safe.
        let fmtChunkSize: UInt32 = isFloat ? 18 : 16

        func append<T: FixedWidthInteger>(_ v: T) {
            withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) }
        }

        let headerBytes: UInt32 = 4 + 8 + fmtChunkSize + 8
        let riffSize: UInt32 = headerBytes + UInt32(dataByteCount)

        data.append(contentsOf: Array("RIFF".utf8))
        append(riffSize)
        data.append(contentsOf: Array("WAVE".utf8))

        data.append(contentsOf: Array("fmt ".utf8))
        append(fmtChunkSize)
        append(UInt16(isFloat ? 3 : 1))                       // 1 = PCM, 3 = IEEE float
        append(UInt16(channels))
        append(UInt32(sampleRate))
        append(UInt32(sampleRate) * UInt32(blockAlign))        // byte rate
        append(UInt16(blockAlign))
        append(UInt16(bitDepth.bits))
        if isFloat { append(UInt16(0)) }                       // cbSize

        data.append(contentsOf: Array("data".utf8))
        append(UInt32(dataByteCount))

        var payload = Data(capacity: dataByteCount)
        switch bitDepth {
        case .float32:
            for s in interleaved {
                withUnsafeBytes(of: s.bitPattern.littleEndian) { payload.append(contentsOf: $0) }
            }
        case .int24:
            for s in interleaved {
                let clamped = max(-1.0, min(1.0, s))
                let v = Int32(clamped * 8_388_607.0)
                payload.append(UInt8(truncatingIfNeeded: v))
                payload.append(UInt8(truncatingIfNeeded: v >> 8))
                payload.append(UInt8(truncatingIfNeeded: v >> 16))
            }
        case .int16:
            for s in interleaved {
                let clamped = max(-1.0, min(1.0, s))
                let v = Int16(clamped * 32_767.0)
                withUnsafeBytes(of: v.littleEndian) { payload.append(contentsOf: $0) }
            }
        }
        data.append(payload)

        try data.write(to: url, options: .atomic)
    }
}

enum BitDepth: String, CaseIterable, Identifiable {
    case int16 = "16-bit"
    case int24 = "24-bit"
    case float32 = "32-bit float"

    var id: String { rawValue }
    var bits: Int { self == .int16 ? 16 : (self == .int24 ? 24 : 32) }
    var bytesPerSample: Int { bits / 8 }
}
