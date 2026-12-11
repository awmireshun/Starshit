import XCTest
@testable import StarshitMusic

final class ProjectModelTests: XCTestCase {
    func testDurationUsesLatestClipEndAcrossTracks() {
        let assetID = UUID()
        let first = Track(
            name: "Vocals",
            kind: .stem,
            colorHex: 0xFFFFFF,
            clips: [
                Clip(assetID: assetID, startFrame: 0, lengthFrames: 44_100),
                Clip(assetID: assetID, startFrame: 88_200, lengthFrames: 22_050)
            ]
        )
        let second = Track(
            name: "Drums",
            kind: .stem,
            colorHex: 0xFFFFFF,
            clips: [
                Clip(assetID: assetID, startFrame: 132_300, lengthFrames: 11_025)
            ]
        )
        let project = Project(name: "Duration", tracks: [first, second])

        XCTAssertEqual(project.durationFrames, 143_325)
    }

    func testEmptyProjectHasZeroDuration() {
        XCTAssertEqual(Project(name: "Empty").durationFrames, 0)
    }

    func testAssetLookupReturnsMatchingAsset() {
        let expected = AudioAsset(
            id: UUID(),
            fileName: "vocals.wav",
            frames: 44_100
        )
        let project = Project(name: "Lookup", assets: [expected])

        XCTAssertEqual(project.asset(expected.id), expected)
        XCTAssertNil(project.asset(UUID()))
    }

    func testRecordedClipAppliesProjectLatencyOffset() {
        let asset = AudioAsset(
            id: UUID(),
            fileName: "take.caf",
            frames: 88_200,
            isRecording: true
        )
        let clip = Clip(
            assetID: asset.id,
            startFrame: 0,
            sourceOffsetFrame: 100,
            lengthFrames: 44_100
        )
        let project = Project(
            name: "Latency",
            latencyOffsetMs: 10,
            assets: [asset]
        )

        XCTAssertEqual(project.effectiveOffsetFrames(for: clip), 541)
    }

    func testProjectCodableRoundTripPreservesTimelineAndMixerState() throws {
        let asset = AudioAsset(
            id: UUID(),
            fileName: "take.caf",
            frames: 88_200,
            isRecording: true,
            latencyFrames: 128
        )
        let clip = Clip(
            id: UUID(),
            assetID: asset.id,
            startFrame: 44_100,
            sourceOffsetFrame: 256,
            lengthFrames: 22_050
        )
        let track = Track(
            name: "Lead vocal",
            kind: .recording,
            colorHex: 0xFF7A7A,
            volume: 0.65,
            pan: -0.35,
            isMuted: true,
            isSolo: false,
            clips: [clip]
        )
        let project = Project(
            id: UUID(),
            name: "Persistence",
            bpm: 96,
            beatsPerBar: 3,
            masterVolume: 0.8,
            latencyOffsetMs: -4.5,
            assets: [asset],
            tracks: [track]
        )

        let data = try JSONEncoder().encode(project)
        let decoded = try JSONDecoder().decode(Project.self, from: data)

        XCTAssertEqual(decoded.id, project.id)
        XCTAssertEqual(decoded.name, project.name)
        XCTAssertEqual(decoded.bpm, project.bpm)
        XCTAssertEqual(decoded.beatsPerBar, project.beatsPerBar)
        XCTAssertEqual(decoded.masterVolume, project.masterVolume)
        XCTAssertEqual(decoded.latencyOffsetMs, project.latencyOffsetMs)
        XCTAssertEqual(decoded.assets, project.assets)
        XCTAssertEqual(decoded.tracks, project.tracks)
        XCTAssertEqual(decoded.tracks.first?.clips.first, clip)
    }

    func testNonRecordingClipKeepsItsSourceOffset() {
        let asset = AudioAsset(
            id: UUID(),
            fileName: "stem.wav",
            frames: 88_200
        )
        let clip = Clip(
            assetID: asset.id,
            startFrame: 0,
            sourceOffsetFrame: 321,
            lengthFrames: 44_100
        )
        let project = Project(
            name: "Stem",
            latencyOffsetMs: 25,
            assets: [asset]
        )

        XCTAssertEqual(project.effectiveOffsetFrames(for: clip), 321)
    }
    func testRemovingUnusedAssetsKeepsAssetsSharedByRemainingClips() {
        let used = AudioAsset(id: UUID(), fileName: "used.wav", frames: 100)
        let unused = AudioAsset(id: UUID(), fileName: "unused.wav", frames: 100)
        let first = Track(
            name: "First",
            kind: .stem,
            colorHex: 0xFFFFFF,
            clips: [Clip(assetID: used.id, startFrame: 0, lengthFrames: 100)]
        )
        let second = Track(
            name: "Second",
            kind: .stem,
            colorHex: 0xFFFFFF,
            clips: [Clip(assetID: used.id, startFrame: 100, lengthFrames: 100)]
        )
        var project = Project(
            name: "Shared asset",
            assets: [used, unused],
            tracks: [first, second]
        )

        project.tracks.removeFirst()
        project.removeUnusedAssets()

        XCTAssertEqual(project.assets.map(\.id), [used.id])
        XCTAssertEqual(project.tracks.count, 1)
    }

    func testRemovingLastClipRemovesOnlyItsUnusedAssetMetadata() {
        let used = AudioAsset(id: UUID(), fileName: "used.wav", frames: 100)
        let other = AudioAsset(id: UUID(), fileName: "other.wav", frames: 100)
        let track = Track(
            name: "First",
            kind: .stem,
            colorHex: 0xFFFFFF,
            clips: [Clip(assetID: used.id, startFrame: 0, lengthFrames: 100)]
        )
        var project = Project(
            name: "Remove clip",
            assets: [used, other],
            tracks: [track]
        )

        project.tracks[0].clips.removeAll()
        project.removeUnusedAssets()

        XCTAssertEqual(project.assets.map(\.id), [other.id])
    }

}
