
import AVFoundation
import Foundation
import Demucs

enum SeparatorError: LocalizedError {
    case decode(String)
    case invalidAudio
    case invalidOutput

    var errorDescription: String? {
        switch self {
        case .decode(let message):
            return "خواندن آهنگ ناموفق بود: \(message)"
        case .invalidAudio:
            return "صدای ورودی خالی یا نامعتبر است."
        case .invalidOutput:
            return "خروجی مدل معتبر نیست."
        }
    }
}

final class Separator {
    static let sampleRate = 44_100.0

    private let model: DemucsModel = .fourStem

    init() {}

    // MARK: - Audio decoding

    static func decode(url: URL) throws -> (left: [Float], right: [Float]) {
        let file = try AVAudioFile(forReading: url)

        guard file.length > 0 else {
            throw SeparatorError.invalidAudio
        }

        // Most music files already decode to non-interleaved 44.1 kHz Float32.
        // Read those incrementally so a second full-length AVAudioPCMBuffer is
        // not allocated alongside the arrays required by the separation model.
        let inputFormat = file.processingFormat
        if inputFormat.sampleRate == sampleRate,
           inputFormat.channelCount == 2,
           inputFormat.commonFormat == .pcmFormatFloat32,
           !inputFormat.isInterleaved {
            return try decodeFloatStereoInChunks(file)
        }

        let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 2,
            interleaved: false
        )!

        guard let converter = AVAudioConverter(
            from: file.processingFormat,
            to: targetFormat
        ) else {
            throw SeparatorError.decode("تبدیل فرمت صوتی ممکن نشد.")
        }

        guard let source = AVAudioPCMBuffer(
            pcmFormat: file.processingFormat,
            frameCapacity: AVAudioFrameCount(file.length)
        ) else {
            throw SeparatorError.decode("ساخت بافر ورودی ناموفق بود.")
        }

        try file.read(into: source)

        let estimated = Int(
            Double(file.length) * sampleRate /
            file.processingFormat.sampleRate
        )

        guard let output = AVAudioPCMBuffer(
            pcmFormat: targetFormat,
            frameCapacity: AVAudioFrameCount(estimated + 4096)
        ) else {
            throw SeparatorError.decode("ساخت بافر خروجی ناموفق بود.")
        }

        var supplied = false
        var conversionError: NSError?

        let conversionStatus = converter.convert(
            to: output,
            error: &conversionError
        ) { _, status in
            if supplied {
                // The complete source file is already in memory. Signal EOF
                // so the converter can flush its resampling/filter tail.
                status.pointee = .endOfStream
                return nil
            }

            supplied = true
            status.pointee = .haveData
            return source
        }

        if conversionStatus == .error {
            throw SeparatorError.decode(
                conversionError?.localizedDescription ?? "تبدیل صدای ورودی ناموفق بود."
            )
        }

        if let conversionError {
            throw SeparatorError.decode(
                conversionError.localizedDescription
            )
        }

        guard let channels = output.floatChannelData,
              output.frameLength > 0 else {
            throw SeparatorError.decode(
                "صدای تبدیل‌شده قابل خواندن نیست."
            )
        }

        let count = Int(output.frameLength)

        return (
            Array(UnsafeBufferPointer(start: channels[0], count: count)),
            Array(UnsafeBufferPointer(start: channels[1], count: count))
        )
    }

    private static func decodeFloatStereoInChunks(
        _ file: AVAudioFile
    ) throws -> (left: [Float], right: [Float]) {
        let chunkSize: AVAudioFrameCount = 16_384
        let expectedFrames = file.length
        var processedFrames: AVAudioFramePosition = 0
        var left: [Float] = []
        var right: [Float] = []

        while file.framePosition < expectedFrames {
            let remaining = file.length - file.framePosition
            let requested = AVAudioFrameCount(
                min(Int64(chunkSize), remaining)
            )

            guard let buffer = AVAudioPCMBuffer(
                pcmFormat: file.processingFormat,
                frameCapacity: requested
            ) else {
                throw SeparatorError.decode("ساخت بافر خواندن آهنگ ناموفق بود.")
            }

            try file.read(into: buffer, frameCount: requested)

            guard buffer.frameLength > 0,
                  let channels = buffer.floatChannelData else {
                throw SeparatorError.decode(
                    "فایل صوتی پیش از خواندن تمام فریم‌های مورد انتظار تمام شد."
                )
            }

            let count = Int(buffer.frameLength)
            processedFrames += AVAudioFramePosition(count)

            left.append(contentsOf: UnsafeBufferPointer(
                start: channels[0],
                count: count
            ))
            right.append(contentsOf: UnsafeBufferPointer(
                start: channels[1],
                count: count
            ))
        }

        guard !left.isEmpty,
              left.count == right.count,
              processedFrames == expectedFrames else {
            throw SeparatorError.decode(
                "تعداد فریم‌های خوانده‌شده با طول فایل صوتی مطابقت ندارد."
            )
        }

        return (left, right)
    }

    // MARK: - WAV output

    static func writeWAV(
        left: [Float],
        right: [Float],
        url: URL
    ) throws {
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Self.sampleRate,
            channels: 2,
            interleaved: false
        )!

        guard left.count == right.count else {
            throw SeparatorError.invalidAudio
        }

        let count = left.count

        guard count > 0,
              let buffer = AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: AVAudioFrameCount(count)
              ),
              let channels = buffer.floatChannelData else {
            throw SeparatorError.invalidAudio
        }

        buffer.frameLength = AVAudioFrameCount(count)

        left.withUnsafeBufferPointer { source in
            channels[0].update(
                from: source.baseAddress!,
                count: count
            )
        }

        right.withUnsafeBufferPointer { source in
            channels[1].update(
                from: source.baseAddress!,
                count: count
            )
        }

        let file = try AVAudioFile(
            forWriting: url,
            settings: format.settings
        )

        try file.write(from: buffer)
    }

    // MARK: - Full song separation

    func separate(
        inputURL: URL,
        outputDir: URL,
        progress: @escaping (Double) -> Void
    ) async throws -> [Stem: URL] {

        let audio = try Self.decode(url: inputURL)

        guard !audio.left.isEmpty,
              audio.left.count == audio.right.count else {
            throw SeparatorError.invalidAudio
        }

        try FileManager.default.createDirectory(
            at: outputDir,
            withIntermediateDirectories: true
        )

        // Configure the local model cache.
        let caches = FileManager.default.urls(
            for: .cachesDirectory,
            in: .userDomainMask
        )[0]

        DemucsEngine.configureCacheDirectory(
            caches.appendingPathComponent("demucs")
        )

        // Download the four-stem model if needed.
        try await DemucsEngine.download(model) { update in
            progress(update.fraction * 0.15)
        }

        // Load the on-device engine.
        let engine = DemucsEngine()

        do {
            try await engine.load(model)
            try await engine.warmup()

            // Separate the stereo audio.
            let separated = try await engine.separate(
                left: audio.left,
                right: audio.right,
                sampleRate: UInt32(Self.sampleRate)
            ) { update in
                progress(0.15 + update.fraction * 0.85)
            }

            var output: [Stem: URL] = [:]

            for separatedStem in separated {
                let appStem: Stem

                switch separatedStem.kind {
                case .vocals:
                    appStem = .vocals
                case .drums:
                    appStem = .drums
                case .bass:
                    appStem = .bass
                case .other:
                    appStem = .other
                default:
                    continue
                }

                let url = outputDir.appendingPathComponent(
                    "\(appStem.rawValue).wav"
                )

                try Self.writeWAV(
                    left: separatedStem.left,
                    right: separatedStem.right,
                    url: url
                )

                output[appStem] = url
            }

            guard output.count == Stem.allCases.count else {
                throw SeparatorError.invalidOutput
            }

            progress(1.0)
            await engine.unload()
            return output
        } catch {
            await engine.unload()
            throw error
        }
    }
}
