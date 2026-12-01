import XCTest
@testable import NightOwlAnalysis

final class GaspTests: XCTestCase {
    private func frame(_ t: Int, _ rms: Double, gasp: Float, speech: Float) -> Frame {
        var f = Frame(tMs: t, rmsDbfs: rms, peakDbfs: rms + 10, snoring: 0, speech: speech, gasp: gasp)
        f.noiseFloor = -72
        return f
    }

    /// 2026-12-01 03:18:54 (a yawn): one Gasp frame between two voiced frames is dropped;
    /// 10:29:11 (a breath, Speech low on both sides) is kept.
    func testVoicedPeakIsNotAGaspCandidate() {
        let frames = [
            frame(0, -44, gasp: 0.03, speech: 0.75), frame(500, -50, gasp: 0.25, speech: 0.13),
            frame(1_000, -64, gasp: 0, speech: 0.75),
            frame(9_000, -60, gasp: 0, speech: 0.02), frame(9_500, -55, gasp: 0.19, speech: 0.02),
            frame(10_000, -56, gasp: 0, speech: 0.13),
        ]
        XCTAssertEqual(Analyzer.gasps(frames).map(\.tMs), [9_500])
    }

    /// Speech on one side only (talking right after a breath) keeps the candidate.
    func testSpeechOnOneSideKeepsCandidate() {
        let frames = [frame(0, -60, gasp: 0, speech: 0.08), frame(500, -45, gasp: 0.77, speech: 0.1),
                      frame(1_000, -50, gasp: 0, speech: 0.51)]
        XCTAssertEqual(Analyzer.gasps(frames).map(\.tMs), [500])
    }
}
