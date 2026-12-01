import Accelerate
import Foundation

/// The mic's steady hiss, measured and taken out for listening (denoise.py
/// noise_profile / denoise / boost): a decision-directed Wiener filter. Per frequency bin:
///
///     noise[f]  = mean hiss power, 4.48 x the square of the 20th percentile of |STFT|
///     post[t,f] = |STFT|^2 / noise[f]: how far this frame stands above the hiss
///     prio[t,f] = alpha * G[t-1,f]^2 * post[t-1,f] + (1 - alpha) * max(post[t,f] - 1, 0)
///     G[t,f]    = max(prio / (1 + prio), floor)
///
/// Leaning on the previous frame keeps the gain steady on plain hiss (a smooth,
/// quieter hiss between snores instead of a twinkle), and the -12 dB floor
/// means nothing is turned down by more than that, so a quiet breath stays
/// audible relative to the hiss around it. Detection never uses this: it's
/// only for the clips.
///
/// Both run frame by frame (a 1024-sample window every 256 samples), so a long
/// clip needs no full-length spectrogram: a 33-minute bout would otherwise
/// take ~500 MB.
public enum Denoise {
    static let nFFT = 1024, hop = 256
    static let bins = nFFT / 2 + 1
    static let noisePercentile = 20.0
    /// |STFT| of hiss is Rayleigh-distributed: mean power = p20^2 * 2 / (-2 ln 0.8).
    static let p20ToPower = Float(2.0 / (-2.0 * log(0.8)))
    static let alpha: Float = 0.98          // ~0.8 s of memory
    static let floor = Float(pow(10.0, -12.0 / 20))

    /// np.hanning(1025)[:-1]: the periodic Hann window.
    static let window: [Float] = (0..<nFFT).map { Float(0.5 - 0.5 * cos(2 * Double.pi * Double($0) / Double(nFFT))) }

    /// Hiss profile of a stretch of audio (a whole 10-minute file, so a clip
    /// full of snoring is not mistaken for noise).
    public static func noiseProfile(_ x: [Float]) -> [Float] {
        let frames = Frames(x)
        let T = frames.count
        var byFrame = [Float](repeating: 0, count: bins * T)     // one row per frame, written in order
        frames.forEach { t, re, im in
            for k in 0..<bins { byFrame[t * bins + k] = (re[k] * re[k] + im[k] * im[k]).squareRoot() }
        }
        var byBin = [Float](repeating: 0, count: bins * T)       // one row per bin
        vDSP_mtrans(byFrame, 1, &byBin, 1, vDSP_Length(bins), vDSP_Length(T))
        byFrame = []
        // numpy's default (linear) percentile needs just two order statistics per bin
        let pos = noisePercentile / 100 * Double(T - 1)
        let lo = Int(pos), frac = Float(pos - Double(lo))
        return byBin.withUnsafeMutableBufferPointer { b in
            (0..<bins).map { k in
                let row = UnsafeMutableBufferPointer(rebasing: b[(k * T)..<((k + 1) * T)])
                let a = select(row, lo)
                guard lo + 1 < T else { return a }
                let next = row[(lo + 1)...].min()!      // after select, everything right of lo is >= it
                return a + frac * (next - a)
            }
        }
    }

    /// The k-th smallest value (quickselect); leaves smaller values before k, larger after.
    static func select(_ v: UnsafeMutableBufferPointer<Float>, _ k: Int) -> Float {
        var lo = 0, hi = v.count - 1
        while lo < hi {
            let pivot = v[(lo + hi) / 2]
            var i = lo, j = hi
            while i <= j {
                while v[i] < pivot { i += 1 }
                while v[j] > pivot { j -= 1 }
                if i <= j { v.swapAt(i, j); i += 1; j -= 1 }
            }
            if k <= j { hi = j } else if k >= i { lo = i } else { return v[k] }
        }
        return v[k]
    }

    /// Hiss removed from x, same length.
    public static func denoise(_ x: [Float], profile: [Float]) -> [Float] {
        let frames = Frames(x)
        let T = frames.count
        let inverse = FFT1024()
        let outLen = hop * (T - 1) + nFFT
        var out = [Float](repeating: 0, count: outLen)
        let noise = profile.map { max($0 * $0 * p20ToPower, 1e-24) }

        // the recursion needs only the previous frame's gain and power-over-hiss per bin
        var gPrev = [Float](repeating: 1, count: bins), postPrev = [Float](repeating: 1, count: bins)
        frames.forEach { t, re, im in
            var re = re, im = im
            for k in 0..<bins {
                let post = (re[k] * re[k] + im[k] * im[k]) / noise[k]
                let prio = alpha * gPrev[k] * gPrev[k] * postPrev[k] + (1 - alpha) * max(post - 1, 0)
                let g = max(prio / (1 + prio), floor)
                gPrev[k] = g; postPrev[k] = post
                re[k] *= g; im[k] *= g
            }
            let y = inverse.inverse(re, im)
            for i in 0..<nFFT { out[t * hop + i] += y[i] * window[i] }
        }

        // divide by the summed squared windows, then drop the padding
        let w2 = window.map { $0 * $0 }
        let start = nFFT / 2
        return (0..<x.count).map { j in
            let i = start + j
            var norm: Float = 0
            var t = max(0, (i - nFFT) / hop)
            while t < T, t * hop <= i {
                let o = i - t * hop
                if o < nFFT { norm += w2[o] }
                t += 1
            }
            return out[i] / max(norm, 1e-8)
        }
    }

    /// A typical bout is turned up ~46 dB (2026-11-30 and 12-01). A clip with no
    /// loud snore would otherwise be turned up until its hiss is as loud as one;
    /// the cap lets a faint bout play faint instead (denoise.py BOOST_MAX_DB).
    public static let boostMaxDb: Float = 52

    /// Turn up for listening: the 99.9th-percentile sample to target, by at most maxGainDb.
    public static func boost(_ x: [Float], target: Float = 0.5, maxGainDb: Float = boostMaxDb) -> [Float] {
        guard !x.isEmpty else { return x }
        var a = x.map(abs)
        vDSP_vsort(&a, vDSP_Length(a.count), 1)
        let pos = 0.999 * Double(a.count - 1)
        let lo = Int(pos), frac = Float(pos - Double(lo))
        let ref = lo + 1 < a.count ? a[lo] + frac * (a[lo + 1] - a[lo]) : a[lo]
        return ref > 0 ? vDSP.multiply(min(target / ref, pow(10, maxGainDb / 20)), x) : x
    }

    /// The STFT frames of (x − mean), padded like denoise.py's _stft:
    /// 512 reflected samples before, 512 + 256 after.
    struct Frames {
        let count: Int
        private let x: [Float], mean: Float

        init(_ x: [Float]) {
            self.x = x
            mean = Float(x.reduce(0.0) { $0 + Double($1) } / Double(max(x.count, 1)))
            count = 1 + (x.count + Denoise.nFFT + Denoise.hop - Denoise.nFFT) / Denoise.hop
        }

        private func padded(_ i: Int) -> Float {
            let pre = Denoise.nFFT / 2
            var j = i - pre
            if j < 0 { j = -j }                               // numpy "reflect"
            if j >= x.count { j = 2 * (x.count - 1) - j }
            return x[min(max(j, 0), x.count - 1)] - mean
        }

        /// body(t, re, im) with numpy-scaled rfft bins 0...512 of frame t.
        func forEach(_ body: (Int, [Float], [Float]) -> Void) {
            let fft = FFT1024()
            var frame = [Float](repeating: 0, count: Denoise.nFFT)
            for t in 0..<count {
                for i in 0..<Denoise.nFFT { frame[i] = padded(t * Denoise.hop + i) * Denoise.window[i] }
                let (re, im) = fft.forward(frame)
                body(t, re, im)
            }
        }
    }
}

/// 1024-point real FFT in numpy's scaling, bins 0...512 unpacked.
final class FFT1024 {
    private let setup = vDSP_create_fftsetup(10, FFTRadix(kFFTRadix2))!
    private var re = [Float](repeating: 0, count: 512), im = [Float](repeating: 0, count: 512)
    deinit { vDSP_destroy_fftsetup(setup) }

    func forward(_ x: [Float]) -> ([Float], [Float]) {
        re.withUnsafeMutableBufferPointer { r in
            im.withUnsafeMutableBufferPointer { i in
                var s = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                x.withUnsafeBytes { vDSP_ctoz($0.bindMemory(to: DSPComplex.self).baseAddress!, 2, &s, 1, 512) }
                vDSP_fft_zrip(setup, &s, 1, 10, FFTDirection(kFFTDirection_Forward))
            }
        }
        var outRe = [Float](repeating: 0, count: 513), outIm = [Float](repeating: 0, count: 513)
        outRe[0] = re[0] / 2; outRe[512] = im[0] / 2           // DC and Nyquist are packed in bin 0
        for k in 1..<512 { outRe[k] = re[k] / 2; outIm[k] = im[k] / 2 }
        return (outRe, outIm)
    }

    /// irfft of bins 0...512 (numpy scaling: divides by n).
    func inverse(_ inRe: [Float], _ inIm: [Float]) -> [Float] {
        re[0] = inRe[0]; im[0] = inRe[512]
        for k in 1..<512 { re[k] = inRe[k]; im[k] = inIm[k] }
        var out = [Float](repeating: 0, count: 1024)
        re.withUnsafeMutableBufferPointer { r in
            im.withUnsafeMutableBufferPointer { i in
                var s = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                vDSP_fft_zrip(setup, &s, 1, 10, FFTDirection(kFFTDirection_Inverse))
                out.withUnsafeMutableBytes { vDSP_ztoc(&s, 1, $0.bindMemory(to: DSPComplex.self).baseAddress!, 2, 512) }
            }
        }
        // vDSP's forward is 2x numpy and a round trip is 2n x: from numpy-scaled bins, divide by n
        return vDSP.multiply(1 / Float(1024), out)
    }
}
