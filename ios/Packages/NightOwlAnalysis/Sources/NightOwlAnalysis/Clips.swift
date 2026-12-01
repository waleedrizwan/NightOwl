import AVFoundation
import Darwin
import Foundation

/// The clips the report plays (analyze.py write_clip; publish.py's AAC):
/// each snoring bout whole plus 2 s either side, and 8 s around each possible
/// gasp, with the hum and the mic's hiss removed and turned up for listening.
public enum Clips {
    static let boutPadMs = 2_000, boutClipCap = 200
    static let gaspClipMs = 8_000, gaspPrerollMs = 3_000
    static let prerollMs = 3_000          // analyze.py CLIP_PREROLL_MS: which capture a clip belongs to
    /// Longer clips are cleaned in 60 s blocks with ~5 s either side thrown away
    /// (see make). Both are whole numbers of the hiss filter's 256-sample hop, so
    /// every block sees the same STFT frames the whole clip would.
    static let blockSamples = 60 * Audio.sampleRate, marginSamples = 320 * Denoise.hop
    /// Up to a block and its margins (70 s), a clip is cleaned in one piece, as analyze.py does.
    static let wholeClipMaxSamples = blockSamples + 2 * marginSamples

    public enum Format: Sendable { case aac, wav }

    /// Writes the night's clips into dir and returns the report with each
    /// bout's and gasp's `clip` set to "<prefix><file name>".
    public static func write(_ result: Analyzer.Result, into dir: URL, prefix: String, format: Format = .aac,
                             progress: (@Sendable (Double) -> Void)? = nil) throws -> NightReport {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ext = format == .aac ? "m4a" : "wav"
        var report = result.report
        let jobs = report.bouts.indices.prefix(boutClipCap).count + report.gasps.count
        var done = 0
        for i in report.bouts.indices.prefix(boutClipCap) {
            try Task.checkCancellation()
            let b = report.bouts[i]
            let name = "snore_\(clock(b.startMs)).\(ext)"
            defer { giveBackFreedMemory() }
            try autoreleasepool {  // the encoder's objects go with each clip, not at the end of the night
                try make(result, t0: b.startMs - boutPadMs, ms: b.endMs - b.startMs + 2 * boutPadMs,
                         to: dir.appendingPathComponent(name), format: format)
            }
            report.bouts[i].clip = prefix + name
            done += 1; progress?(Double(done) / Double(jobs))
        }
        for i in report.gasps.indices {
            try Task.checkCancellation()
            let g = report.gasps[i]
            let name = "gasp_\(clock(g.tMs)).\(ext)"
            defer { giveBackFreedMemory() }
            try autoreleasepool {  // the encoder's objects go with each clip, not at the end of the night
                try make(result, t0: g.tMs - gaspPrerollMs, ms: gaspClipMs, to: dir.appendingPathComponent(name), format: format)
            }
            report.gasps[i].clip = prefix + name
            done += 1; progress?(Double(done) / Double(jobs))
        }
        return report
    }

    /// The allocator keeps large freed blocks (each clip's working copies) for
    /// reuse instead of returning them, and iOS counts them against the app.
    /// On the Mac this doesn't reach that cache (~300 MB of the 660 MB peak
    /// there); on the iPhone memory does fall back between clips with it
    /// (2026-12-01: peak 498 MB, down from 1.7 GB before blocks and this).
    static func giveBackFreedMemory() {
        malloc_zone_pressure_relief(nil, 0)
    }

    static func make(_ r: Analyzer.Result, t0: Int, ms: Int, to url: URL, format: Format) throws {
        let segs = r.segments
        let si = segs.firstIndex { $0.anchorMs <= t0 + prerollMs && t0 + prerollMs < $0.endMs } ?? segs.count - 1
        let seg = segs[si]
        let s0 = floorDiv((t0 - seg.anchorMs) * Audio.sampleRate, 1000)
        let a = max(0, s0), b = min(seg.count, s0 + ms * Audio.sampleRate / 1000)   // as seg.read clamps
        guard a < b else { return }
        // hum tones and hiss profile of the file the clip starts in (measured
        // over 10 minutes, so a clip full of snoring is not mistaken for noise)
        let chunk = seg.chunks.firstIndex { $0.segmentOffset <= a && a < $0.segmentOffset + $0.count } ?? 0
        let index = segs[..<si].reduce(0) { $0 + $1.chunks.count } + chunk   // tones/profiles are per chunk, all segments
        let clean = Denoise.boost(try cleaned(seg, a..<b, tones: r.tones[index], profile: r.profiles[index]))
        // the same rounding to 16-bit as denoise.write_wav
        let pcm = clean.map { Int16(max(-32768, min(32767, ($0 * 32768).rounded(.toNearestOrEven)))) }
        try? FileManager.default.removeItem(at: url)
        switch format {
        case .wav: try writeWav(pcm, to: url)
        case .aac: try writeAAC(pcm, to: url)
        }
    }

    /// The clip's samples with the hum and hiss removed (not yet turned up).
    static func cleaned(_ seg: Segment, _ range: Range<Int>, tones: [Double], profile: [Float],
                        wholeMax: Int = wholeClipMaxSamples) throws -> [Float] {
        func piece(_ lo: Int, _ hi: Int) throws -> [Float] {
            let x = try seg.read(lo, hi).map { Double($0) / 32768 }
            return Denoise.denoise(Hum.removeHum(x, tones: tones), profile: profile)
        }
        // A bout can run for half an hour. Cleaned in one piece, that took ~2 GB:
        // several full-length copies, and an FFT setup per clip length that
        // Accelerate never gives back (RealFFT keeps them). Clips over 70 s are
        // cleaned in 60 s blocks instead, so no FFT is longer than ~1.3M points,
        // each block with ~5 s either side that is thrown away: the hum notches
        // ring for well under a second, and the hiss filter remembers ~0.8 s
        // (its 0.98-per-frame memory is down to 0.002 after the 320-frame margin).
        var clean: [Float]
        if range.count <= wholeMax {
            clean = try piece(range.lowerBound, range.upperBound)
        } else {
            clean = []
            clean.reserveCapacity(range.count)
            for start in stride(from: range.lowerBound, to: range.upperBound, by: blockSamples) {
                let end = min(start + blockSamples, range.upperBound)
                let lo = max(range.lowerBound, start - marginSamples), hi = min(range.upperBound, end + marginSamples)
                let block = try autoreleasepool { try piece(lo, hi) }
                clean += block[(start - lo)..<(end - lo)]
            }
        }
        return clean
    }

    static func writeWav(_ pcm: [Int16], to url: URL) throws {
        var d = Data()
        func u32(_ v: Int) { withUnsafeBytes(of: UInt32(v).littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: Int) { withUnsafeBytes(of: UInt16(v).littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: "RIFF".utf8); u32(36 + 2 * pcm.count); d.append(contentsOf: "WAVEfmt ".utf8)
        u32(16); u16(1); u16(1); u32(Audio.sampleRate); u32(2 * Audio.sampleRate); u16(2); u16(16)
        d.append(contentsOf: "data".utf8); u32(2 * pcm.count)
        pcm.withUnsafeBytes { d.append(contentsOf: $0) }
        try d.write(to: url, options: .atomic)
    }

    /// AAC in an .m4a at 32 kbit/s, like publish.py's afconvert: ~7x smaller than WAV.
    static func writeAAC(_ pcm: [Int16], to url: URL) throws {
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: Audio.sampleRate,
                                       AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 32_000]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatInt16, interleaved: false)
        let format = file.processingFormat
        let step = 16_000 * 10
        for start in stride(from: 0, to: pcm.count, by: step) {
            let n = min(step, pcm.count - start)
            guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)) else { continue }
            buf.frameLength = AVAudioFrameCount(n)
            pcm.withUnsafeBufferPointer { src in
                buf.int16ChannelData![0].update(from: src.baseAddress! + start, count: n)
            }
            try file.write(from: buf)
        }
    }

    static func clock(_ ms: Int) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH-mm-ss"
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = Audio.timeZone
        return f.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
    }

    /// Python's //.
    static func floorDiv(_ a: Int, _ b: Int) -> Int { a >= 0 ? a / b : -((-a + b - 1) / b) }
}
