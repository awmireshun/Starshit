
import AVFoundation
import Accelerate
import CoreML
import Foundation
import Darwin

enum SeparatorError: LocalizedError {
    case modelMissing
    case invalidModel(String)
    case decode(String)
    case prediction(String)
    case invalidOutput
    case invalidAudio

    var errorDescription: String? {
        switch self {
        case .modelMissing:
            return "مدل HTDemucs در پروژه پیدا نشد."
        case .invalidModel(let message):
            return "ساختار مدل نامعتبر است: \(message)"
        case .decode(let message):
            return "خواندن آهنگ ناموفق بود: \(message)"
        case .prediction(let message):
            return "اجرای مدل ناموفق بود: \(message)"
        case .invalidOutput:
            return "خروجی مدل معتبر نیست."
        case .invalidAudio:
            return "صدای ورودی خالی یا نامعتبر است."
        }
    }
}

final class Separator {
    static let sampleRate = 44_100.0
    static let segment = 343_980
    static let overlap = 0.25

    private let model: MLModel
    private let fftSize = 4096
    private let hopSize = 1024
    private let bins = 2048
    private let frames = 336

    private var window: [Float] {
        (0..<fftSize).map {
            Float(0.5 * (1 - cos(2 * Double.pi * Double($0) / Double(fftSize))))
        }
    }

    init() throws {
        let name = "HTDemucs_SourceSeparation_F32"

        guard let url = Bundle.main.url(
            forResource: name,
            withExtension: "mlmodelc"
        ) else {
            throw SeparatorError.modelMissing
        }

        let config = MLModelConfiguration()
        config.computeUnits = .cpuOnly

        do {
            model = try MLModel(contentsOf: url, configuration: config)
        } catch {
            throw SeparatorError.invalidModel(error.localizedDescription)
        }

        let inputs = model.modelDescription.inputDescriptionsByName

        guard inputs["audio_waveform"]?.multiArrayConstraint != nil,
              inputs["spectral_magnitude"]?.multiArrayConstraint != nil else {
            throw SeparatorError.invalidModel(
                "ورودی‌های audio_waveform و spectral_magnitude پیدا نشدند."
            )
        }
    }

    // MARK: Audio decoding

    static func decode(url: URL) throws -> (left: [Float], right: [Float]) {
        let file = try AVAudioFile(forReading: url)

        guard file.length > 0 else {
            throw SeparatorError.invalidAudio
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

        converter.convert(to: output, error: &conversionError) { _, status in
            if supplied {
                status.pointee = .noDataNow
                return nil
            }

            supplied = true
            status.pointee = .haveData
            return source
        }

        if let conversionError {
            throw SeparatorError.decode(conversionError.localizedDescription)
        }

        guard let channels = output.floatChannelData,
              output.frameLength > 0 else {
            throw SeparatorError.decode("صدای تبدیل‌شده قابل خواندن نیست.")
        }

        let count = Int(output.frameLength)

        return (
            Array(UnsafeBufferPointer(start: channels[0], count: count)),
            Array(UnsafeBufferPointer(start: channels[1], count: count))
        )
    }

    // MARK: Core ML array conversion

    private func makeArray(
        values: [Float],
        shape: [Int],
        dataType: MLMultiArrayDataType
    ) throws -> MLMultiArray {
        let expectedCount = shape.reduce(1, *)

        guard values.count == expectedCount else {
            throw SeparatorError.invalidModel(
                "تعداد داده‌های ورودی با ابعاد آرایه هماهنگ نیست."
            )
        }

        let array = try MLMultiArray(
            shape: shape.map { NSNumber(value: $0) },
            dataType: dataType
        )

        switch dataType {
        case .float32:
            values.withUnsafeBufferPointer { source in
                memcpy(
                    array.dataPointer,
                    source.baseAddress!,
                    values.count * MemoryLayout<Float>.size
                )
            }

        case .float16:
            values.withUnsafeBufferPointer { source in
                var src = vImage_Buffer(
                    data: UnsafeMutableRawPointer(
                        mutating: source.baseAddress!
                    ),
                    height: 1,
                    width: vImagePixelCount(values.count),
                    rowBytes: values.count * 4
                )

                var dst = vImage_Buffer(
                    data: array.dataPointer,
                    height: 1,
                    width: vImagePixelCount(values.count),
                    rowBytes: values.count * 2
                )

                let result = vImageConvert_PlanarFtoPlanar16F(
                    &src, &dst, 0
                )

                guard result == kvImageNoError else {
                    throw SeparatorError.invalidModel(
                        "تبدیل ورودی Float16 ناموفق بود."
                    )
                }
            }

        default:
            throw SeparatorError.invalidModel(
                "نوع داده ورودی پشتیبانی نمی‌شود."
            )
        }

        return array
    }

    private func floatValues(from array: MLMultiArray) throws -> [Float] {
        let count = array.count

        switch array.dataType {
        case .float32:
            let pointer = array.dataPointer.bindMemory(
                to: Float.self,
                capacity: count
            )
            return Array(UnsafeBufferPointer(start: pointer, count: count))

        case .float16:
            var result = [Float](repeating: 0, count: count)

            var src = vImage_Buffer(
                data: array.dataPointer,
                height: 1,
                width: vImagePixelCount(count),
                rowBytes: count * 2
            )

            result.withUnsafeMutableBufferPointer { destination in
                var dst = vImage_Buffer(
                    data: destination.baseAddress!,
                    height: 1,
                    width: vImagePixelCount(count),
                    rowBytes: count * 4
                )

                _ = vImageConvert_Planar16FtoPlanarF(
                    &src, &dst, 0
                )
            }

            return result

        default:
            throw SeparatorError.invalidOutput
        }
    }

    // MARK: STFT

    private func reflectPad(
        _ signal: [Float],
        left: Int,
        right: Int
    ) -> [Float] {
        let count = signal.count
        var result = [Float](
            repeating: 0,
            count: count + left + right
        )

        for i in 0..<left {
            result[i] = signal[left - i]
        }

        result.replaceSubrange(
            left..<(left + count),
            with: signal
        )

        for i in 0..<right {
            result[left + count + i] = signal[count - 2 - i]
        }

        return result
    }

    private func forwardSTFT(
        _ signal: [Float]
    ) -> (real: [Float], imag: [Float]) {
        let log2n = vDSP_Length(log2(Float(fftSize)))
        let half = fftSize / 2

        guard let setup = vDSP_create_fftsetup(
            log2n, FFTRadix(kFFTRadix2)
        ) else {
            return ([], [])
        }

        defer {
            vDSP_destroy_fftsetup(setup)
        }

        let totalFrames = (signal.count - fftSize) / hopSize + 1

        var real = [Float](repeating: 0, count: bins * totalFrames)
        var imag = [Float](repeating: 0, count: bins * totalFrames)

        let win = window
        var frame = [Float](repeating: 0, count: fftSize)
        var rp = [Float](repeating: 0, count: half)
        var ip = [Float](repeating: 0, count: half)

        for f in 0..<totalFrames {
            let start = f * hopSize

            signal.withUnsafeBufferPointer { source in
                frame.withUnsafeMutableBufferPointer { destination in
                    memcpy(
                        destination.baseAddress!,
                        source.baseAddress! + start,
                        fftSize * 4
                    )
                }
            }

            vDSP_vmul(
                frame, 1, win, 1,
                &frame, 1, vDSP_Length(fftSize)
            )

            frame.withUnsafeBufferPointer { source in
                source.baseAddress!.withMemoryRebound(
                    to: DSPComplex.self,
                    capacity: half
                ) { complex in
                    rp.withUnsafeMutableBufferPointer { realBuffer in
                        ip.withUnsafeMutableBufferPointer { imagBuffer in
                            var split = DSPSplitComplex(
                                realp: realBuffer.baseAddress!,
                                imagp: imagBuffer.baseAddress!
                            )

                            vDSP_ctoz(
                                complex, 2, &split, 1,
                                vDSP_Length(half)
                            )
                        }
                    }
                }
            }

            rp.withUnsafeMutableBufferPointer { realBuffer in
                ip.withUnsafeMutableBufferPointer { imagBuffer in
                    var split = DSPSplitComplex(
                        realp: realBuffer.baseAddress!,
                        imagp: imagBuffer.baseAddress!
                    )

                    vDSP_fft_zrip(
                        setup, &split, 1, log2n,
                        FFTDirection(kFFTDirection_Forward)
                    )
                }
            }

            real[f] = rp[0] * 0.5

            for k in 1..<bins {
                let index = k * totalFrames + f
                real[index] = rp[k] * 0.5
                imag[index] = ip[k] * 0.5
            }
        }

        return (real, imag)
    }

    private func spectralInput(
        left: [Float],
        right: [Float]
    ) -> [Float] {
        let padLeft = hopSize / 2 * 3
        let padRight = padLeft + frames * hopSize - Self.segment
        let channelSize = bins * frames

        var result = [Float](
            repeating: 0,
            count: 4 * channelSize
        )

        for (channel, signal) in [left, right].enumerated() {
            let padded = reflectPad(
                signal,
                left: padLeft,
                right: padRight
            )

            let spectrum = forwardSTFT(padded)

            guard spectrum.real.count >= channelSize,
                  spectrum.imag.count >= channelSize else {
                continue
            }

            let realChannel = channel * 2
            let imagChannel = channel * 2 + 1

            for i in 0..<channelSize {
                result[realChannel * channelSize + i] =
                    spectrum.real[i]
                result[imagChannel * channelSize + i] =
                    spectrum.imag[i]
            }
        }

        var scale = Float(1.0 / sqrt(Double(fftSize)))

        vDSP_vsmul(
            result, 1, &scale,
            &result, 1, vDSP_Length(result.count)
        )

        return result
    }

    // MARK: Inverse STFT

    private func inverseSTFT(
        real: [Float],
        imag: [Float],
        outputLength: Int
    ) -> [Float] {
        let log2n = vDSP_Length(log2(Float(fftSize)))
        let half = fftSize / 2
        let totalFrames = real.count / bins

        guard let setup = vDSP_create_fftsetup(
            log2n, FFTRadix(kFFTRadix2)
        ) else {
            return []
        }

        defer {
            vDSP_destroy_fftsetup(setup)
        }

        var output = [Float](repeating: 0, count: outputLength)
        var windowSum = [Float](repeating: 0, count: outputLength)
        var rp = [Float](repeating: 0, count: half)
        var ip = [Float](repeating: 0, count: half)
        var frame = [Float](repeating: 0, count: fftSize)

        let win = window

        for f in 0..<totalFrames {
            rp[0] = real[f] * 2
            ip[0] = 0

            for k in 1..<bins {
                let index = k * totalFrames + f
                rp[k] = real[index] * 2
                ip[k] = imag[index] * 2
            }

            rp.withUnsafeMutableBufferPointer { realBuffer in
                ip.withUnsafeMutableBufferPointer { imagBuffer in
                    var split = DSPSplitComplex(
                        realp: realBuffer.baseAddress!,
                        imagp: imagBuffer.baseAddress!
                    )

                    vDSP_fft_zrip(
                        setup, &split, 1, log2n,
                        FFTDirection(kFFTDirection_Inverse)
                    )
                }
            }

            rp.withUnsafeBufferPointer { realBuffer in
                ip.withUnsafeBufferPointer { imagBuffer in
                    var split = DSPSplitComplex(
                        realp: UnsafeMutablePointer(
                            mutating: realBuffer.baseAddress!
                        ),
                        imagp: UnsafeMutablePointer(
                            mutating: imagBuffer.baseAddress!
                        )
                    )

                    frame.withUnsafeMutableBufferPointer { destination in
                        destination.baseAddress!.withMemoryRebound(
                            to: DSPComplex.self,
                            capacity: half
                        ) { complex in
                            vDSP_ztoc(
                                &split, 1, complex, 2,
                                vDSP_Length(half)
                            )
                        }
                    }
                }
            }

            var scale = Float(1.0 / Double(2 * fftSize))

            vDSP_vsmul(
                frame, 1, &scale,
                &frame, 1, vDSP_Length(fftSize)
            )

            vDSP_vmul(
                frame, 1, win, 1,
                &frame, 1, vDSP_Length(fftSize)
            )

            let start = f * hopSize

            for i in 0..<fftSize {
                let index = start + i

                if index < outputLength {
                    output[index] += frame[i]
                    windowSum[index] += win[i] * win[i]
                }
            }
        }

        for i in 0..<outputLength {
            if windowSum[i] > 1e-8 {
                output[i] /= windowSum[i]
            }
        }

        return output
    }

    private func inverseSpec(
        real: [Float],
        imag: [Float]
    ) -> [Float] {
        let totalFrames = frames + 4
        let pad = hopSize / 2 * 3
        let center = fftSize / 2

        var paddedReal = [Float](
            repeating: 0, count: bins * totalFrames
        )
        var paddedImag = [Float](
            repeating: 0, count: bins * totalFrames
        )

        for bin in 0..<bins {
            for frame in 0..<frames {
                paddedReal[bin * totalFrames + frame + 2] =
                    real[bin * frames + frame]

                paddedImag[bin * totalFrames + frame + 2] =
                    imag[bin * frames + frame]
            }
        }

        let length = (totalFrames - 1) * hopSize + fftSize

        let raw = inverseSTFT(
            real: paddedReal,
            imag: paddedImag,
            outputLength: length
        )

        let start = center + pad

        guard raw.count >= start + Self.segment else {
            return [Float](repeating: 0, count: Self.segment)
        }

        return Array(raw[start..<(start + Self.segment)])
    }

    // MARK: Model output extraction

    private func channel2D(
        _ values: [Float],
        _ array: MLMultiArray,
        channel: Int
    ) -> [Float] {
        let strides = array.strides.map { $0.intValue }
        let base = channel * strides[1]

        var result = [Float](repeating: 0, count: bins * frames)

        for h in 0..<bins {
            for w in 0..<frames {
                result[h * frames + w] =
                    values[base + h * strides[2] + w * strides[3]]
            }
        }

        return result
    }

    private func channel1D(
        _ values: [Float],
        _ array: MLMultiArray,
        channel: Int
    ) -> [Float] {
        let strides = array.strides.map { $0.intValue }
        let base = channel * strides[1]

        var result = [Float](repeating: 0, count: Self.segment)

        for i in 0..<Self.segment {
            result[i] = values[base + i * strides[2]]
        }

        return result
    }

    // MARK: One segment

    private func processSegment(
        left: [Float],
        right: [Float]
    ) throws -> [(left: [Float], right: [Float])] {
        guard left.count == Self.segment,
              right.count == Self.segment else {
            throw SeparatorError.invalidAudio
        }

        let spectralValues = spectralInput(
            left: left,
            right: right
        )

        let descriptions = model.modelDescription.inputDescriptionsByName

        guard let waveformType =
                descriptions["audio_waveform"]?
                    .multiArrayConstraint?.dataType,
              let spectralType =
                descriptions["spectral_magnitude"]?
                    .multiArrayConstraint?.dataType else {
            throw SeparatorError.invalidModel(
                "نوع داده ورودی مدل مشخص نیست."
            )
        }

        let waveform = try makeArray(
            values: left + right,
            shape: [1, 2, Self.segment],
            dataType: waveformType
        )

        let spectral = try makeArray(
            values: spectralValues,
            shape: [1, 4, bins, frames],
            dataType: spectralType
        )

        let provider = try MLDictionaryFeatureProvider(
            dictionary: [
                "audio_waveform": MLFeatureValue(multiArray: waveform),
                "spectral_magnitude": MLFeatureValue(multiArray: spectral)
            ]
        )

        let output: MLFeatureProvider

        do {
            output = try model.prediction(from: provider)
        } catch {
            throw SeparatorError.prediction(error.localizedDescription)
        }

        guard let freqArray =
                output.featureValue(for: "freq_output")?.multiArrayValue,
              let timeArray =
                output.featureValue(for: "time_output")?.multiArrayValue else {
            throw SeparatorError.invalidOutput
        }

        let freqValues = try floatValues(from: freqArray)
        let timeValues = try floatValues(from: timeArray)

        guard freqArray.shape.count == 4,
              timeArray.shape.count == 3,
              freqArray.shape[1].intValue >= 16,
              timeArray.shape[1].intValue >= 8,
              freqArray.shape[2].intValue == bins,
              freqArray.shape[3].intValue == frames,
              timeArray.shape[2].intValue == Self.segment else {
            throw SeparatorError.invalidOutput
        }

        guard freqValues.allSatisfy(\.isFinite),
              timeValues.allSatisfy(\.isFinite) else {
            throw SeparatorError.invalidOutput
        }

        var results: [(left: [Float], right: [Float])] = []
        var scale = Float(sqrt(Double(fftSize)))

        for stem in Stem.allCases {
            let index = stem.modelIndex

            let timeLeft = channel1D(
                timeValues, timeArray, channel: 2 * index
            )

            let timeRight = channel1D(
                timeValues, timeArray, channel: 2 * index + 1
            )

            var stemLeft = timeLeft
            var stemRight = timeRight

            let freqLR = channel2D(
                freqValues, freqArray, channel: 4 * index
            )

            let freqLI = channel2D(
                freqValues, freqArray, channel: 4 * index + 1
            )

            let freqRR = channel2D(
                freqValues, freqArray, channel: 4 * index + 2
            )

            let freqRI = channel2D(
                freqValues, freqArray, channel: 4 * index + 3
            )

            var freqLeft = inverseSpec(
                real: freqLR,
                imag: freqLI
            )

            var freqRight = inverseSpec(
                real: freqRR,
                imag: freqRI
            )

            vDSP_vsmul(
                freqLeft, 1, &scale,
                &freqLeft, 1, vDSP_Length(freqLeft.count)
            )

            vDSP_vsmul(
                freqRight, 1, &scale,
                &freqRight, 1, vDSP_Length(freqRight.count)
            )

            vDSP_vadd(
                freqLeft, 1, timeLeft, 1,
                &stemLeft, 1, vDSP_Length(Self.segment)
            )

            vDSP_vadd(
                freqRight, 1, timeRight, 1,
                &stemRight, 1, vDSP_Length(Self.segment)
            )

            results.append((stemLeft, stemRight))
        }

        return results
    }

    // MARK: WAV output

    private func writeWAV(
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

        let count = min(left.count, right.count)

        guard count > 0,
              let buffer = AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: AVAudioFrameCount(count)
              ) else {
            throw SeparatorError.invalidAudio
        }

        buffer.frameLength = AVAudioFrameCount(count)

        left.withUnsafeBufferPointer { source in
            buffer.floatChannelData![0].update(
                from: source.baseAddress!,
                count: count
            )
        }

        right.withUnsafeBufferPointer { source in
            buffer.floatChannelData![1].update(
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

    // MARK: Full song separation

    func separate(
        inputURL: URL,
        outputDir: URL,
        progress: @escaping (Double) -> Void
    ) throws -> [Stem: URL] {
        let audio = try Self.decode(url: inputURL)
        let total = audio.left.count

        guard total > 0,
              audio.right.count == total else {
            throw SeparatorError.invalidAudio
        }

        try FileManager.default.createDirectory(
            at: outputDir,
            withIntermediateDirectories: true
        )

        let stride = Int(
            Double(Self.segment) * (1 - Self.overlap)
        )

        let chunkCount = max(
            1,
            Int(
                ceil(
                    Double(max(0, total - Self.segment)) /
                    Double(stride)
                )
            ) + 1
        )

        var accumulatedLeft = Stem.allCases.map {
            _ in [Float](repeating: 0, count: total)
        }

        var accumulatedRight = Stem.allCases.map {
            _ in [Float](repeating: 0, count: total)
        }

        var weightSum = [Float](repeating: 0, count: total)

        let half = Self.segment / 2
        var weight = [Float](repeating: 0, count: Self.segment)

        for i in 0..<half {
            weight[i] = Float(i + 1)
        }

        for i in half..<Self.segment {
            weight[i] = Float(Self.segment - i)
        }

        var maximum: Float = 0

        vDSP_maxv(
            weight, 1, &maximum,
            vDSP_Length(weight.count)
        )

        if maximum > 0 {
            var inverse = 1 / maximum

            vDSP_vsmul(
                weight, 1, &inverse,
                &weight, 1, vDSP_Length(weight.count)
            )
        }

        for chunk in 0..<chunkCount {
            let offset = min(
                chunk * stride,
                max(0, total - Self.segment)
            )

            let chunkLength = min(
                Self.segment,
                total - offset
            )

            var segmentLeft = Array(
                audio.left[offset..<(offset + chunkLength)]
            )

            var segmentRight = Array(
                audio.right[offset..<(offset + chunkLength)]
            )

            if chunkLength < Self.segment {
                let padding = Self.segment - chunkLength

                segmentLeft.append(
                    contentsOf: repeatElement(0, count: padding)
                )

                segmentRight.append(
                    contentsOf: repeatElement(0, count: padding)
                )
            }

            let stems = try processSegment(
                left: segmentLeft,
                right: segmentRight
            )

            for stemIndex in Stem.allCases.indices {
                for i in 0..<chunkLength {
                    let w = weight[i]

                    accumulatedLeft[stemIndex][offset + i] +=
                        stems[stemIndex].left[i] * w

                    accumulatedRight[stemIndex][offset + i] +=
                        stems[stemIndex].right[i] * w
                }
            }

            for i in 0..<chunkLength {
                weightSum[offset + i] += weight[i]
            }

            progress(
                Double(chunk + 1) / Double(chunkCount)
            )
        }

        var result: [Stem: URL] = [:]

        for (index, stem) in Stem.allCases.enumerated() {
            for i in 0..<total {
                let weight = weightSum[i]

                if weight > 1e-8 {
                    accumulatedLeft[index][i] /= weight
                    accumulatedRight[index][i] /= weight
                }
            }

            let url = outputDir.appendingPathComponent(
                "\(stem.rawValue).wav"
            )

            try writeWAV(
                left: accumulatedLeft[index],
                right: accumulatedRight[index],
                url: url
            )

            result[stem] = url
        }

        return result
    }
}
