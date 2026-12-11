
import Foundation

struct AudioAsset: Codable, Identifiable, Hashable {
    var id = UUID()
    var fileName: String
    var frames: Int64
    var isRecording = false
    var latencyFrames: Int64 = 0
}

struct Clip: Codable, Identifiable, Hashable {
    var id = UUID()
    var assetID: UUID
    var startFrame: Int64
    var sourceOffsetFrame: Int64 = 0
    var lengthFrames: Int64
}

struct Track: Codable, Identifiable, Hashable {
    enum Kind: String, Codable {
        case stem
        case recording
    }

    var id = UUID()
    var name: String
    var kind: Kind
    var colorHex: UInt32
    var volume: Float = 1
    var pan: Float = 0
    var isMuted = false
    var isSolo = false
    var clips: [Clip] = []
}

struct Project: Codable, Identifiable {
    var id = UUID()
    var name: String
    var createdAt = Date()
    var bpm: Double = 120
    var beatsPerBar = 4
    var masterVolume: Float = 1
    var latencyOffsetMs: Double = 0
    var assets: [AudioAsset] = []
    var tracks: [Track] = []

    static let sampleRate = 44_100.0

    var durationFrames: Int64 {
        tracks
            .flatMap(\.clips)
            .map { $0.startFrame + $0.lengthFrames }
            .max() ?? 0
    }

    func asset(_ id: UUID) -> AudioAsset? {
        assets.first { $0.id == id }
    }

    /// Drops asset metadata that is no longer referenced by any timeline clip.
    /// Source files are intentionally left on disk to avoid destructive deletion.
    mutating func removeUnusedAssets() {
        let referencedIDs = Set(
            tracks.flatMap(\.clips).map(\.assetID)
        )
        assets.removeAll { !referencedIDs.contains($0.id) }
    }

    func effectiveOffsetFrames(for clip: Clip) -> Int64 {
        guard let asset = asset(clip.assetID),
              asset.isRecording else {
            return clip.sourceOffsetFrame
        }

        return clip.sourceOffsetFrame
            + Int64(latencyOffsetMs / 1000 * Self.sampleRate)
    }
}

// MARK: - Backward-compatible project decoding

extension AudioAsset {
    private enum CodingKeys: String, CodingKey {
        case id, fileName, frames, isRecording, latencyFrames
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        fileName = try values.decode(String.self, forKey: .fileName)
        frames = try values.decode(Int64.self, forKey: .frames)
        isRecording = try values.decodeIfPresent(Bool.self, forKey: .isRecording) ?? false
        latencyFrames = try values.decodeIfPresent(Int64.self, forKey: .latencyFrames) ?? 0
    }
}

extension Clip {
    private enum CodingKeys: String, CodingKey {
        case id, assetID, startFrame, sourceOffsetFrame, lengthFrames
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        assetID = try values.decode(UUID.self, forKey: .assetID)
        startFrame = try values.decode(Int64.self, forKey: .startFrame)
        sourceOffsetFrame = try values.decodeIfPresent(Int64.self, forKey: .sourceOffsetFrame) ?? 0
        lengthFrames = try values.decode(Int64.self, forKey: .lengthFrames)
    }
}

extension Track {
    private enum CodingKeys: String, CodingKey {
        case id, name, kind, colorHex, volume, pan, isMuted, isSolo, clips
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try values.decode(String.self, forKey: .name)
        kind = try values.decodeIfPresent(Kind.self, forKey: .kind) ?? .stem
        colorHex = try values.decodeIfPresent(UInt32.self, forKey: .colorHex) ?? 0x7B8DA6
        volume = try values.decodeIfPresent(Float.self, forKey: .volume) ?? 1
        pan = try values.decodeIfPresent(Float.self, forKey: .pan) ?? 0
        isMuted = try values.decodeIfPresent(Bool.self, forKey: .isMuted) ?? false
        isSolo = try values.decodeIfPresent(Bool.self, forKey: .isSolo) ?? false
        clips = try values.decodeIfPresent([Clip].self, forKey: .clips) ?? []
    }
}

extension Project {
    private enum CodingKeys: String, CodingKey {
        case id, name, createdAt, bpm, beatsPerBar, masterVolume
        case latencyOffsetMs, assets, tracks
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try values.decode(String.self, forKey: .name)
        if let isoDate = try? values.decode(Date.self, forKey: .createdAt) {
            createdAt = isoDate
        } else if let legacyTimestamp = try? values.decode(Double.self, forKey: .createdAt),
                  legacyTimestamp.isFinite {
            // Earlier project files used JSONEncoder's default numeric Date format.
            createdAt = Date(timeIntervalSince1970: legacyTimestamp)
        } else {
            createdAt = Date()
        }
        bpm = try values.decodeIfPresent(Double.self, forKey: .bpm) ?? 120
        beatsPerBar = try values.decodeIfPresent(Int.self, forKey: .beatsPerBar) ?? 4
        masterVolume = try values.decodeIfPresent(Float.self, forKey: .masterVolume) ?? 1
        latencyOffsetMs = try values.decodeIfPresent(Double.self, forKey: .latencyOffsetMs) ?? 0
        assets = try values.decodeIfPresent([AudioAsset].self, forKey: .assets) ?? []
        tracks = try values.decodeIfPresent([Track].self, forKey: .tracks) ?? []
    }
}
