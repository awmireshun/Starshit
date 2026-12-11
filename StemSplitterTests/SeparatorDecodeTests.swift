import AVFoundation
import XCTest
@testable import StarshitMusic

final class SeparatorDecodeTests: XCTestCase {
    func testDecodeResamples48kHzStereoAndPreservesTheEndOfAudio() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("StarshitDecode-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: folder,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: folder) }

        let sourceURL = folder.appendingPathComponent("48k-stereo.wav")
        let sourceRate = 48_000.0
        let frameCount = 48_000
        let sourceFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sourceRate,
            channels: 2,
            interleaved: false
        )!

        do {
            let file = try AVAudioFile(
                forWriting: sourceURL,
                settings: sourceFormat.settings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            let buffer = AVAudioPCMBuffer(
                pcmFormat: sourceFormat,
                frameCapacity: AVAudioFrameCount(frameCount)
            )!
            buffer.frameLength = AVAudioFrameCount(frameCount)
            let channels = buffer.floatChannelData!

            for frame in 0..<frameCount {
                let sample = Float(
                    sin(2 * Double.pi * 440 * Double(frame) / sourceRate)
                )
                channels[0][frame] = sample * 0.2
                channels[1][frame] = sample * -0.1
            }

            try file.write(from: buffer)
        }

        let decoded = try Separator.decode(url: sourceURL)
        let expectedFrames = Int(
            (Double(frameCount) * 44_100 / sourceRate).rounded()
        )

        XCTAssertEqual(decoded.left.count, decoded.right.count)
        XCTAssertLessThanOrEqual(abs(decoded.left.count - expectedFrames), 2)
        XCTAssertLessThanOrEqual(abs(decoded.right.count - expectedFrames), 2)

        let tailStart = max(0, decoded.left.count - 100)
        let leftTailRMS = sqrt(
            decoded.left[tailStart...].reduce(0.0) {
                $0 + Double($1 * $1)
            } / Double(decoded.left.count - tailStart)
        )
        let rightTailRMS = sqrt(
            decoded.right[tailStart...].reduce(0.0) {
                $0 + Double($1 * $1)
            } / Double(decoded.right.count - tailStart)
        )

        XCTAssertGreaterThan(leftTailRMS, 0.05)
        XCTAssertGreaterThan(rightTailRMS, 0.025)
    }
    func testChunkedFloatStereoDecodePreservesExactFrameCountAndTail() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("StarshitChunkDecode-\\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: folder,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: folder) }

        let sourceURL = folder.appendingPathComponent("chunked.wav")
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Separator.sampleRate,
            channels: 2,
            interleaved: false
        )!
        let frameCount = 16_384 * 2 + 777

        do {
            let file = try AVAudioFile(
                forWriting: sourceURL,
                settings: format.settings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            let buffer = AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: AVAudioFrameCount(frameCount)
            )!
            buffer.frameLength = AVAudioFrameCount(frameCount)
            let channels = buffer.floatChannelData!

            for frame in 0..<frameCount {
                channels[0][frame] = 0.125
                channels[1][frame] = -0.25
            }
            channels[0][frameCount - 1] = 0.75
            channels[1][frameCount - 1] = -0.875
            try file.write(from: buffer)
        }

        let decoded = try Separator.decode(url: sourceURL)

        XCTAssertEqual(decoded.left.count, frameCount)
        XCTAssertEqual(decoded.right.count, frameCount)
        XCTAssertEqual(decoded.left.last!, 0.75, accuracy: 0.0001)
        XCTAssertEqual(decoded.right.last!, -0.875, accuracy: 0.0001)
    }

    func testWriteWAVRejectsMismatchedStereoChannelLengths() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("StarshitInvalidStereo-\\(UUID().uuidString).wav")

        XCTAssertThrowsError(
            try Separator.writeWAV(
                left: [0.1, 0.2, 0.3],
                right: [0.1, 0.2],
                url: url
            )
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

}
