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
}
