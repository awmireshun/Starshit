import AVFoundation
import XCTest
@testable import StarshitMusic

final class ProjectMixdownExporterTests: XCTestCase {
    private let sampleRate = Project.sampleRate

    func testOverlappingTracksAreSummedAndMasterVolumeIsApplied() throws {
        let folder = try makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let asset = try makeAsset(
            folder: folder,
            fileName: "tone.wav",
            left: [0.25, 0.25, 0.25, 0.25],
            right: [0.25, 0.25, 0.25, 0.25]
        )
        let first = Track(
            name: "A", kind: .stem, colorHex: 0,
            volume: 0.5,
            clips: [Clip(assetID: asset.id, startFrame: 0, lengthFrames: 4)]
        )
        let second = Track(
            name: "B", kind: .stem, colorHex: 0,
            volume: 0.5,
            clips: [Clip(assetID: asset.id, startFrame: 0, lengthFrames: 4)]
        )
        let project = Project(
            name: "Overlap",
            masterVolume: 0.5,
            assets: [asset],
            tracks: [first, second]
        )

        let output = folder.appendingPathComponent("mix.wav")
        try ProjectMixdownExporter.export(
            project: project,
            audioFolder: folder,
            destination: output
        )
        let samples = try readSamples(output)

        XCTAssertEqual(samples.left.count, 4)
        for value in samples.left {
            XCTAssertEqual(value, 0.125, accuracy: 0.0001)
        }
        for value in samples.right {
            XCTAssertEqual(value, 0.125, accuracy: 0.0001)
        }
    }

    func testSoloOverridesMuteAndExcludesNonSoloTracks() throws {
        let folder = try makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let quiet = try makeAsset(
            folder: folder, fileName: "quiet.wav",
            left: [0.2, 0.2], right: [0.2, 0.2]
        )
        let loud = try makeAsset(
            folder: folder, fileName: "loud.wav",
            left: [0.7, 0.7], right: [0.7, 0.7]
        )
        let mutedSolo = Track(
            name: "Muted Solo", kind: .stem, colorHex: 0,
            isMuted: true, isSolo: true,
            clips: [Clip(assetID: quiet.id, startFrame: 0, lengthFrames: 2)]
        )
        let ordinary = Track(
            name: "Ordinary", kind: .stem, colorHex: 0,
            clips: [Clip(assetID: loud.id, startFrame: 0, lengthFrames: 2)]
        )
        let project = Project(
            name: "Solo",
            assets: [quiet, loud],
            tracks: [mutedSolo, ordinary]
        )

        let output = folder.appendingPathComponent("solo.wav")
        try ProjectMixdownExporter.export(
            project: project,
            audioFolder: folder,
            destination: output
        )
        let samples = try readSamples(output)

        XCTAssertEqual(samples.left[0], 0.2, accuracy: 0.0001)
        XCTAssertEqual(samples.right[0], 0.2, accuracy: 0.0001)
    }

    func testHardRightPanAndNegativeSourceOffsetAreApplied() throws {
        let folder = try makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let asset = try makeAsset(
            folder: folder,
            fileName: "recording.wav",
            left: [0.1, 0.2, 0.3, 0.4],
            right: [0.1, 0.2, 0.3, 0.4],
            isRecording: true
        )
        let track = Track(
            name: "Recording", kind: .recording, colorHex: 0,
            pan: 1,
            clips: [Clip(assetID: asset.id, startFrame: 0, lengthFrames: 4)]
        )
        let project = Project(
            name: "Offset",
            latencyOffsetMs: -(2.0 / sampleRate * 1000),
            assets: [asset],
            tracks: [track]
        )

        let output = folder.appendingPathComponent("offset.wav")
        try ProjectMixdownExporter.export(
            project: project,
            audioFolder: folder,
            destination: output
        )
        let samples = try readSamples(output)

        XCTAssertEqual(samples.left.count, 4)
        XCTAssertEqual(samples.left[0], 0, accuracy: 0.0001)
        XCTAssertEqual(samples.left[1], 0, accuracy: 0.0001)
        XCTAssertEqual(samples.right[0], 0, accuracy: 0.0001)
        XCTAssertEqual(samples.right[1], 0, accuracy: 0.0001)
        XCTAssertEqual(samples.right[2], 0.1, accuracy: 0.0001)
        XCTAssertEqual(samples.right[3], 0.2, accuracy: 0.0001)
    }

    func testMutedTrackIsExcludedWhenNoTrackIsSolo() throws {
        let folder = try makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let mutedAsset = try makeAsset(
            folder: folder, fileName: "muted.wav",
            left: [0.8, 0.8], right: [0.8, 0.8]
        )
        let audibleAsset = try makeAsset(
            folder: folder, fileName: "audible.wav",
            left: [0.3, 0.3], right: [0.3, 0.3]
        )
        let mutedTrack = Track(
            name: "Muted", kind: .stem, colorHex: 0,
            isMuted: true,
            clips: [Clip(assetID: mutedAsset.id, startFrame: 0, lengthFrames: 2)]
        )
        let audibleTrack = Track(
            name: "Audible", kind: .stem, colorHex: 0,
            clips: [Clip(assetID: audibleAsset.id, startFrame: 0, lengthFrames: 2)]
        )
        let project = Project(
            name: "Mute",
            assets: [mutedAsset, audibleAsset],
            tracks: [mutedTrack, audibleTrack]
        )

        let output = folder.appendingPathComponent("mute.wav")
        try ProjectMixdownExporter.export(
            project: project,
            audioFolder: folder,
            destination: output
        )
        let samples = try readSamples(output)

        XCTAssertEqual(samples.left[0], 0.3, accuracy: 0.0001)
        XCTAssertEqual(samples.right[0], 0.3, accuracy: 0.0001)
    }

    func testClipTimelineStartAndPositiveSourceOffsetAreApplied() throws {
        let folder = try makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let asset = try makeAsset(
            folder: folder,
            fileName: "source.wav",
            left: [0.1, 0.2, 0.3, 0.4],
            right: [0.1, 0.2, 0.3, 0.4]
        )
        let track = Track(
            name: "Edited clip", kind: .stem, colorHex: 0,
            clips: [
                Clip(
                    assetID: asset.id,
                    startFrame: 2,
                    sourceOffsetFrame: 1,
                    lengthFrames: 2
                )
            ]
        )
        let project = Project(
            name: "Clip offsets",
            assets: [asset],
            tracks: [track]
        )

        let output = folder.appendingPathComponent("clip-offset.wav")
        try ProjectMixdownExporter.export(
            project: project,
            audioFolder: folder,
            destination: output
        )
        let samples = try readSamples(output)

        XCTAssertEqual(samples.left.count, 4)
        XCTAssertEqual(samples.left[0], 0, accuracy: 0.0001)
        XCTAssertEqual(samples.left[1], 0, accuracy: 0.0001)
        XCTAssertEqual(samples.left[2], 0.2, accuracy: 0.0001)
        XCTAssertEqual(samples.left[3], 0.3, accuracy: 0.0001)
        XCTAssertEqual(samples.right[2], 0.2, accuracy: 0.0001)
        XCTAssertEqual(samples.right[3], 0.3, accuracy: 0.0001)
    }

    func testHardLeftPanAndTrackVolumeAreApplied() throws {
        let folder = try makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let asset = try makeAsset(
            folder: folder,
            fileName: "left-pan.wav",
            left: [0.4, 0.6],
            right: [0.4, 0.6]
        )
        let track = Track(
            name: "Left", kind: .stem, colorHex: 0,
            volume: 0.5,
            pan: -1,
            clips: [Clip(assetID: asset.id, startFrame: 0, lengthFrames: 2)]
        )
        let project = Project(
            name: "Left pan",
            masterVolume: 0.5,
            assets: [asset],
            tracks: [track]
        )

        let output = folder.appendingPathComponent("left-pan-mix.wav")
        try ProjectMixdownExporter.export(
            project: project,
            audioFolder: folder,
            destination: output
        )
        let samples = try readSamples(output)

        XCTAssertEqual(samples.left[0], 0.1, accuracy: 0.0001)
        XCTAssertEqual(samples.left[1], 0.15, accuracy: 0.0001)
        XCTAssertEqual(samples.right[0], 0, accuracy: 0.0001)
        XCTAssertEqual(samples.right[1], 0, accuracy: 0.0001)
    }

    func testClipCrossingMixdownBlockBoundaryPreservesSamples() throws {
        let folder = try makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let asset = try makeAsset(
            folder: folder,
            fileName: "boundary-source.wav",
            left: [0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7, 0.8],
            right: [0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7, 0.8]
        )
        let track = Track(
            name: "Boundary clip", kind: .stem, colorHex: 0,
            clips: [
                Clip(
                    assetID: asset.id,
                    startFrame: 8_190,
                    sourceOffsetFrame: 2,
                    lengthFrames: 4
                )
            ]
        )
        let project = Project(
            name: "Block boundary",
            assets: [asset],
            tracks: [track]
        )

        let output = folder.appendingPathComponent("block-boundary.wav")
        try ProjectMixdownExporter.export(
            project: project,
            audioFolder: folder,
            destination: output
        )
        let samples = try readSamples(output)

        XCTAssertEqual(samples.left.count, 8_194)
        XCTAssertEqual(samples.left[8_189], 0, accuracy: 0.0001)
        XCTAssertEqual(samples.left[8_190], 0.3, accuracy: 0.0001)
        XCTAssertEqual(samples.left[8_191], 0.4, accuracy: 0.0001)
        XCTAssertEqual(samples.left[8_192], 0.5, accuracy: 0.0001)
        XCTAssertEqual(samples.left[8_193], 0.6, accuracy: 0.0001)
        XCTAssertEqual(samples.right[8_192], 0.5, accuracy: 0.0001)
    }

    func testMixdownPreservesFloatHeadroomWithoutHardClipping() throws {
        let folder = try makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let asset = try makeAsset(
            folder: folder,
            fileName: "headroom.wav",
            left: [0.8, 0.8],
            right: [0.7, 0.7]
        )
        let first = Track(
            name: "First", kind: .stem, colorHex: 0,
            clips: [Clip(assetID: asset.id, startFrame: 0, lengthFrames: 2)]
        )
        let second = Track(
            name: "Second", kind: .stem, colorHex: 0,
            clips: [Clip(assetID: asset.id, startFrame: 0, lengthFrames: 2)]
        )
        let project = Project(
            name: "Headroom",
            assets: [asset],
            tracks: [first, second]
        )

        let output = folder.appendingPathComponent("headroom-mix.wav")
        try ProjectMixdownExporter.export(
            project: project,
            audioFolder: folder,
            destination: output
        )
        let samples = try readSamples(output)

        XCTAssertEqual(samples.left[0], 1.6, accuracy: 0.0001)
        XCTAssertEqual(samples.right[0], 1.4, accuracy: 0.0001)
    }

    func testStereoChannelsRemainIndependentDuringMixdown() throws {
        let folder = try makeTemporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let asset = try makeAsset(
            folder: folder,
            fileName: "stereo.wav",
            left: [0.25, 0.5],
            right: [-0.5, -0.25]
        )
        let track = Track(
            name: "Stereo", kind: .stem, colorHex: 0,
            clips: [Clip(assetID: asset.id, startFrame: 0, lengthFrames: 2)]
        )
        let project = Project(
            name: "Stereo channels",
            assets: [asset],
            tracks: [track]
        )

        let output = folder.appendingPathComponent("stereo-mix.wav")
        try ProjectMixdownExporter.export(
            project: project,
            audioFolder: folder,
            destination: output
        )
        let samples = try readSamples(output)

        XCTAssertEqual(samples.left[0], 0.25, accuracy: 0.0001)
        XCTAssertEqual(samples.left[1], 0.5, accuracy: 0.0001)
        XCTAssertEqual(samples.right[0], -0.5, accuracy: 0.0001)
        XCTAssertEqual(samples.right[1], -0.25, accuracy: 0.0001)
    }

    private func makeTemporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("StarshitMixdown-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: folder,
            withIntermediateDirectories: true
        )
        return folder
    }

    private func makeAsset(
        folder: URL,
        fileName: String,
        left: [Float],
        right: [Float],
        isRecording: Bool = false
    ) throws -> AudioAsset {
        precondition(left.count == right.count)
        let url = folder.appendingPathComponent(fileName)
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 2,
            interleaved: false
        )!
        let file = try AVAudioFile(
            forWriting: url,
            settings: format.settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(left.count)
        )!
        buffer.frameLength = AVAudioFrameCount(left.count)
        let channels = buffer.floatChannelData!
        for index in left.indices {
            channels[0][index] = left[index]
            channels[1][index] = right[index]
        }
        try file.write(from: buffer)

        return AudioAsset(
            fileName: fileName,
            frames: Int64(left.count),
            isRecording: isRecording
        )
    }

    private func readSamples(_ url: URL) throws -> (left: [Float], right: [Float]) {
        let file = try AVAudioFile(forReading: url)
        let count = AVAudioFrameCount(file.length)
        let buffer = AVAudioPCMBuffer(
            pcmFormat: file.processingFormat,
            frameCapacity: count
        )!
        try file.read(into: buffer)
        let channels = buffer.floatChannelData!
        return (
            (0..<Int(buffer.frameLength)).map { channels[0][$0] },
            (0..<Int(buffer.frameLength)).map { channels[1][$0] }
        )
    }
}
