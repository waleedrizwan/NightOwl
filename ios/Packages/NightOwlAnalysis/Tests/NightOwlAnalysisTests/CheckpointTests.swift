import XCTest
@testable import NightOwlAnalysis

final class CheckpointTests: XCTestCase {
    /// A night analyzed from checkpoints, whole or after losing some of them
    /// (a run cut short), must come out exactly as one analyzed in one go.
    func testResumedRunMatchesAFreshOne() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("owl-checkpoints-\(UUID().uuidString)")
        let night = root.appendingPathComponent("2026-01-02")
        let kept = root.appendingPathComponent("kept")
        try fm.createDirectory(at: night, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        // three back-to-back 20 s files (one capture, so frames straddle the joins) and one after a gap
        var seed: UInt64 = 42
        func noise() -> Double {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Double(Int64(bitPattern: seed >> 11) % 2000) / 2000 - 0.5
        }
        for (k, name) in ["02-00-00", "02-00-20", "02-00-40", "02-05-00"].enumerated() {
            let pcm = (0..<(20 * Audio.sampleRate)).map { i -> Int16 in
                let t = Double(i) / Double(Audio.sampleRate)
                let burst = Int(t) % 4 == k % 4 ? 0.3 * sin(2 * .pi * 180 * t) : 0
                return Int16((0.05 * sin(2 * .pi * 60 * t) + burst + 0.02 * noise()) * 32767)
            }
            try Clips.writeWav(pcm, to: night.appendingPathComponent("2026-01-02_\(name).wav"))
        }

        let analyzer = Analyzer(workers: 2, computeUnits: .cpuOnly)
        let fresh = try await analyzer.analyze(night: night)
        XCTAssertGreaterThan(fresh.frames.count, 100)

        let first = try await analyzer.analyze(night: night, checkpoints: kept)
        XCTAssertEqual(first.frames, fresh.frames, "saving checkpoints must not change the result")
        let files = try fm.contentsOfDirectory(atPath: kept.path).sorted()
        XCTAssertEqual(files.count, 8, "tones and part for each of 4 files: \(files)")

        // cut short: the last two files never finished
        for f in files where f.contains("02-00-40") || f.contains("02-05-00") {
            try fm.removeItem(at: kept.appendingPathComponent(f))
        }
        let resumed = try await analyzer.analyze(night: night, checkpoints: kept)
        XCTAssertEqual(resumed.frames, fresh.frames)
        XCTAssertEqual(resumed.tones, fresh.tones)
        XCTAssertEqual(resumed.profiles, fresh.profiles)

        // everything kept: nothing to redo, same answer
        let stamps = try files.map { try fm.attributesOfItem(atPath: kept.appendingPathComponent($0).path)[.modificationDate] as! Date }
        let again = try await analyzer.analyze(night: night, checkpoints: kept)
        XCTAssertEqual(again.frames, fresh.frames)
        XCTAssertEqual(try files.map { try fm.attributesOfItem(atPath: kept.appendingPathComponent($0).path)[.modificationDate] as! Date },
                       stamps, "a fully resumed run rewrites nothing")
    }

    /// A file that grew since its checkpoint (recording went on) is analyzed again.
    func testCheckpointOfAChangedFileIsIgnored() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("owl-checkpoints-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let kept = Checkpoints(dir)
        let url = dir.appendingPathComponent("2026-01-02_02-00-00.wav")
        let before = Chunk(url: url, wallStartMs: 0, dataOffset: 44, count: 1000)
        let after = Chunk(url: url, wallStartMs: 0, dataOffset: 44, count: 2000)
        kept.save(tones: [60, 120], for: before)
        XCTAssertEqual(kept.tones(for: before), [60, 120])
        XCTAssertNil(kept.tones(for: after))

        let part = Checkpoints.Part(frames: [], head: [1], tail: [2], profile: [3])
        kept.save(part, for: before, anchorMs: 5, tones: [60])
        XCTAssertNotNil(kept.part(for: before, anchorMs: 5, tones: [60]))
        XCTAssertNil(kept.part(for: before, anchorMs: 5, tones: [60, 61]), "different hum removed: different audio")
        XCTAssertNil(kept.part(for: after, anchorMs: 5, tones: [60]))
    }
}
