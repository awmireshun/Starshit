import AVFoundation
import XCTest
@testable import StarshitMusic

final class WaveformPeaksTests: XCTestCase {
    func testComputesPeaksAcrossChannelsAndFinalPartialBin() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("StarshitWaveform-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: folder,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: folder) }

        let url = folder.appendingPathComponent("waveform.wav")
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Project.sampleRate,
            channels: 2,
            interleaved: false
        )!
        let frameCount = 1_500

        do {
            let file = try AVAudioFile(
                forWriting: url,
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
                channels[0][frame] = frame < 1_024 ? 0.2 : 0.3
                channels[1][frame] = frame < 1_024 ? 0.1 : 0.4
            }
            channels[1][300] = -0.7
            channels[0][1_499] = -0.8
            try file.write(from: buffer)
        }

        let peaks = try WaveformPeaks.compute(url: url)

        XCTAssertEqual(peaks.count, 2)
        XCTAssertEqual(peaks[0], 0.7, accuracy: 0.0001)
        XCTAssertEqual(peaks[1], 0.8, accuracy: 0.0001)
    }
}
