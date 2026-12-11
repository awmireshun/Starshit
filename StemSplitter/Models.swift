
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
