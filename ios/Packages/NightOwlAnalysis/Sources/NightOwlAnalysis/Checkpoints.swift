import Foundation

/// Per-file analysis results kept on disk, so a run that was cut short (iOS
/// ending the background task, the app being closed) picks up at the file it
/// stopped on. A checkpoint is only used if the file, its place in the night
/// and the hum tones removed from it are all what they were when it was made.
struct Checkpoints: Sendable {
    /// Bump when the analysis changes what it computes per file.
    static let version = 1

    let dir: URL

    init(_ dir: URL) {
        self.dir = dir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    struct Part: Codable {
        var frames: [Frame]
        var head: [Float], tail: [Float]     // first and last second, for frames straddling two files
        var profile: [Float]
    }

    private struct Key: Codable, Equatable {
        var version = Checkpoints.version
        var samples: Int, segmentOffset: Int, anchorMs: Int
        var tones: [Double]
    }
    private struct SavedTones: Codable { var key: Key, tones: [Double] }
    private struct SavedPart: Codable { var key: Key, part: Part }

    func tones(for c: Chunk) -> [Double]? {
        guard let s: SavedTones = load(c, "tones"), s.key == tonesKey(c) else { return nil }
        return s.tones
    }

    func save(tones: [Double], for c: Chunk) {
        store(SavedTones(key: tonesKey(c), tones: tones), c, "tones")
    }

    func part(for c: Chunk, anchorMs: Int, tones: [Double]) -> Part? {
        let key = Key(samples: c.count, segmentOffset: c.segmentOffset, anchorMs: anchorMs, tones: tones)
        guard let s: SavedPart = load(c, "part"), s.key == key else { return nil }
        return s.part
    }

    func save(_ part: Part, for c: Chunk, anchorMs: Int, tones: [Double]) {
        let key = Key(samples: c.count, segmentOffset: c.segmentOffset, anchorMs: anchorMs, tones: tones)
        store(SavedPart(key: key, part: part), c, "part")
    }

    // MARK: -

    /// A file's own tones depend only on its audio.
    private func tonesKey(_ c: Chunk) -> Key { Key(samples: c.count, segmentOffset: 0, anchorMs: 0, tones: []) }

    private func url(_ c: Chunk, _ kind: String) -> URL {
        dir.appendingPathComponent("\(c.url.deletingPathExtension().lastPathComponent).\(kind).plist")
    }

    private func load<T: Decodable>(_ c: Chunk, _ kind: String) -> T? {
        guard let data = try? Data(contentsOf: url(c, kind)) else { return nil }
        return try? PropertyListDecoder().decode(T.self, from: data)
    }

    /// Best effort: a checkpoint that can't be written only costs a redo.
    private func store<T: Encodable>(_ value: T, _ c: Chunk, _ kind: String) {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let data = try? encoder.encode(value) else { return }
        try? data.write(to: url(c, kind), options: .atomic)
    }
}
