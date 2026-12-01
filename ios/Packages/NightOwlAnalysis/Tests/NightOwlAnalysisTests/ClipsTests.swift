import XCTest
@testable import NightOwlAnalysis

final class ClipsTests: XCTestCase {
    /// A long clip cleaned in blocks (to keep memory down) must sound the same
    /// as one cleaned in one piece: rounding-level differences only.
    func testBlockedCleaningMatchesWholeClip() throws {
        let fm = FileManager.default
        let night = fm.temporaryDirectory.appendingPathComponent("owl-clips-\(UUID().uuidString)")
        try fm.createDirectory(at: night, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: night) }

        // three back-to-back 2-minute files: hum, a steady tone, snore-like bursts, hiss
        var seed: UInt64 = 7
        func noise() -> Double {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Double(Int64(bitPattern: seed >> 11) % 2000) / 2000 - 0.5
        }
        for (k, name) in ["02-00-00", "02-02-00", "02-04-00"].enumerated() {
            let pcm = (0..<(120 * Audio.sampleRate)).map { i -> Int16 in
                let t = Double(k * 120) + Double(i) / Double(Audio.sampleRate)
                let burst = Int(t / 3) % 2 == 0 ? 0.3 * sin(2 * .pi * 140 * t) * sin(.pi * t / 3) : 0
                return Int16((0.05 * sin(2 * .pi * 60 * t) + 0.02 * sin(2 * .pi * 1234 * t) + burst + 0.02 * noise()) * 32767)
            }
            try Clips.writeWav(pcm, to: night.appendingPathComponent("2026-01-02_\(name).wav"))
        }
        let segs = try Recording.segments(in: night)
        XCTAssertEqual(segs.count, 1)
        let seg = segs[0]
        let first = try seg.chunks[0].samples()
        let tones = Hum.findTones(first)
        let profile = Denoise.noiseProfile(Hum.removeHum(first, tones: tones))

        // 5 minutes starting mid-file: several blocks, block edges inside files and across a join
        let range = 30 * Audio.sampleRate..<330 * Audio.sampleRate
        XCTAssertGreaterThan(range.count, Clips.wholeClipMaxSamples, "must take the blocked path")
        let blocked = try Clips.cleaned(seg, range, tones: tones, profile: profile)
        let whole = try Clips.cleaned(seg, range, tones: tones, profile: profile, wholeMax: .max)

        XCTAssertEqual(blocked.count, whole.count)
        var err = 0.0, sig = 0.0, worst: Float = 0
        for i in whole.indices {
            let d = blocked[i] - whole[i]
            err += Double(d * d); sig += Double(whole[i] * whole[i])
            worst = max(worst, abs(d))
        }
        let snr = 10 * log10(sig / max(err, 1e-30))
        XCTAssertGreaterThan(snr, 70, "blocked vs whole: \(snr) dB")
        XCTAssertLessThan(worst, 3.0 / 32768, "largest difference, in 16-bit steps: \(worst * 32768)")
    }
}
