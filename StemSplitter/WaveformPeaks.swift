
import AVFoundation
import Accelerate
import Foundation

enum WaveformPeaks {

    static let binFrames = 1024

    static func compute(url: URL) throws -> [Float] {

        let file = try AVAudioFile(forReading: url)

        let chunk: AVAudioFrameCount = 65_536

        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: file.processingFormat,
            frameCapacity: chunk
        ) else {
            throw WaveformError.bufferAllocation
        }

        let expectedFrames = file.length
        var processedFrames: AVAudioFramePosition = 0
        var peaks = [Float]()

        peaks.reserveCapacity(
            Int(expectedFrames) / binFrames + 1
        )

        while file.framePosition < expectedFrames {

            try file.read(
                into: buffer,
                frameCount: chunk
            )

            let count = Int(buffer.frameLength)

            guard count > 0 else {
                throw WaveformError.unexpectedEndOfFile
            }

            processedFrames += AVAudioFramePosition(count)

            guard let channels = buffer.floatChannelData,
                  buffer.format.channelCount > 0 else {
                throw WaveformError.unsupportedFormat
            }

            var index = 0

            while index < count {

                let length = vDSP_Length(
                    min(binFrames, count - index)
                )

                var peak: Float = 0

                for channel in 0..<Int(buffer.format.channelCount) {

                    var channelPeak: Float = 0

                    vDSP_maxmgv(
                        channels[channel] + index,
                        1,
                        &channelPeak,
                        length
                    )

                    peak = max(peak, channelPeak)
                }

                peaks.append(peak)

                index += binFrames
            }
        }

        guard processedFrames == expectedFrames else {
            throw WaveformError.unexpectedEndOfFile
        }

        return peaks
    }
}

enum WaveformError: LocalizedError {

    case bufferAllocation
    case unsupportedFormat
    case unexpectedEndOfFile

    var errorDescription: String? {

        switch self {

        case .bufferAllocation:
            return "ساخت بافر نمایش موج صدا ناموفق بود."

        case .unsupportedFormat:
            return "فرمت فایل برای محاسبه موج صدا پشتیبانی نمی‌شود."

        case .unexpectedEndOfFile:
            return "فایل صوتی هنگام محاسبهٔ شکل موج زودتر از حد انتظار تمام شد."
        }
    }
}
