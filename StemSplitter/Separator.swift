import AVFoundation
import Accelerate
import CoreML
/// The four stems shown in the app.
enum Stem: Int, CaseIterable, Identifiable {
    case vocals, drums, bass, other
    var id: Int { rawValue }
    var fileName: String { ["vocals", "drums", "bass", "other"][rawValue] }
    var title: String { ["🎤 وکال", "🥁 درام / بیت", "🎸 بیس", "🎹 بقیه سازها"][rawValue] }
    var modelChannel: Int {
        switch self {
        case .drums: return 0
        case .bass: return 2
        case .other: return 4
        case .vocals: return 6
        }
    }
}
enum SeparatorError: LocalizedError {
    case modelMissing
    case decode(String)
    case predict(String)
    var errorDescription: String? {
        switch self {
        case .modelMissing: return "فایل مدل htdemucs.mlpackage داخل پروژه نیست (README را ببین)."
        case .decode(let m): return "خواندن آهنگ ناموفق بود: \(m)"
        case .predict(let m): return "خطا در اجرای مدل: \(m)"
        }
    }
}
final class Separator {
    static let sampleRate = 44_100.0
    static let segment = 343_980
    static let overlap = 0.25
    private let model: MLModel
    init() throws {
        let url = Bundle.main.url(forResource: "htdemucs", withExtension: "mlmodelc")
            ?? Bundle.main.url(forResource: "htdemucs", withExtension: "mlpackage")
        guard let url else { throw SeparatorError.modelMissing }
        let config = MLModelConfiguration()
        config.computeUnits = .cpuOnly
        model = try MLModel(contentsOf: url, configuration: config)
    }
    // MARK: - Decoding
    static func decode(url: URL) throws -> (left: [Float], right: [Float]) {
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: url)
        } catch {
            throw SeparatorError.decode(error.localizedDescription)
        }
        let outFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 2,
            interleaved: false
        )!
        guard let converter = AVAudioConverter(from: file.processingFormat, to: outFormat) else {
            throw SeparatorError.decode("فرمت پشتیبانی نمی‌شود")
        }
        var left = [Float]()
        var right = [Float]()
        let estimate = Int(Double(file.length) * sampleRate / file.processingFormat.sampleRate) + 4096
        left.reserveCapacity(estimate)
        right.reserveCapacity(estimate)
        var finished = false
        var inputReadError: Error?
        while !finished {
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: 32_768) else {
                throw SeparatorError.decode("ساخت بافر خروجی ممکن نشد")
            }
            var conversionError: NSError?
            let status = converter.convert(to: outBuf, error: &conversionError) { _, inStatus in
                guard let inBuf = AVAudioPCMBuffer(
                    pcmFormat: file.processingFormat,
                    frameCapacity: 16_384
                ) else {
                    inputReadError = SeparatorError.decode("ساخت بافر ورودی ممکن نشد")
                    inStatus.pointee = .endOfStream
                    return nil
                }
                do {
                    try file.read(into: inBuf)
                } catch {
                    inputReadError = error
                    inStatus.pointee = .endOfStream
                    return nil
                }
                if inBuf.frameLength == 0 {
                    inStatus.pointee = .endOfStream
                    return nil
                }
                inStatus.pointee = .haveData
                return inBuf
            }
            if let inputReadError {
                throw SeparatorError.decode(inputReadError.localizedDescription)
            }
            if let conversionError {
                throw SeparatorError.decode(conversionError.localizedDescription)
            }
            if outBuf.frameLength > 0, let ch = outBuf.floatChannelData {
                let n = Int(outBuf.frameLength)
                left.append(contentsOf: UnsafeBufferPointer(start: ch[0], count: n))
                right.append(contentsOf: UnsafeBufferPointer(start: ch[1], count: n))
            }
            if status == .error {
                throw SeparatorError.decode("تبدیل فرمت صوتی ناموفق بود")
            }
            if status == .endOfStream {
                finished = true
            }
        }
        return (left, right)
    }
    // MARK: - Separation
    func separate(
        inputURL: URL,
        outputDir: URL,
        progress: @escaping (Double) -> Void
    ) throws -> [Stem: URL] {
        let (left, right) = try Self.decode(url: inputURL)
        let total = left.count
        guard total > 0 else {
            throw SeparatorError.decode("آهنگ خالی است")
        }
        let n = vDSP_Length(total)
        var leftMean: Float = 0
        var rightMean: Float = 0
        var leftMeanSq: Float = 0
        var rightMeanSq: Float = 0
        vDSP_meanv(left, 1, &leftMean, n)
        vDSP_meanv(right, 1, &rightMean, n)
        vDSP_measqv(left, 1, &leftMeanSq, n)
        vDSP_measqv(right, 1, &rightMeanSq, n)
        let mean = (leftMean + rightMean) * 0.5
        let meanSquare = (leftMeanSq + rightMeanSq) * 0.5
        let variance = max(meanSquare - mean * mean, 0)
        let std = max(variance.squareRoot(), 1e-8)
        let L = Self.segment
        let stride = Int(Double(L) * (1 - Self.overlap))
        let weight: [Float] = (0..<L).map {
            Float(min($0 + 1, L - $0))
        }
        var acc = [[Float]](
            repeating: [Float](repeating: 0, count: L),
            count: 8
        )
        var wsum = [Float](repeating: 0, count: L)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: Self.sampleRate,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false
        ]
        var writers: [Stem: AVAudioFile] = [:]
        var urls: [Stem: URL] = [:]
        var completed = false
        defer {
            if !completed {
                writers.removeAll()
                for url in urls.values {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }
        try FileManager.default.createDirectory(
            at: outputDir,
            withIntermediateDirectories: true
        )
        for stem in Stem.allCases {
            let url = outputDir.appendingPathComponent("\(stem.fileName).wav")
            writers[stem] = try AVAudioFile(forWriting: url, settings: settings)
            urls[stem] = url
        }
        var start = 0
        var isLast = false
        while !isLast {
            try autoreleasepool {
                let input = try MLMultiArray(
                    shape: [1, 2, NSNumber(value: L)],
                    dataType: .float32
                )
                let ip = input.dataPointer.bindMemory(to: Float.self, capacity: input.count)
                let chStride = input.strides[1].intValue
                let tStride = input.strides[2].intValue
                guard chStride > 0,
                      tStride > 0,
                      chStride + (L - 1) * tStride < input.count else {
                    throw SeparatorError.predict("ساختار حافظه ورودی مدل معتبر نیست")
                }
                for t in 0..<L {
                    let src = start + t
                    if src < total {
                        ip[t * tStride] = (left[src] - mean) / std
                        ip[chStride + t * tStride] = (right[src] - mean) / std
                    } else {
                        ip[t * tStride] = 0
                        ip[chStride + t * tStride] = 0
                    }
                }
                let provider = try MLDictionaryFeatureProvider(
                    dictionary: ["mix": MLFeatureValue(multiArray: input)]
                )
                let output: MLFeatureProvider
                do {
                    output = try model.prediction(from: provider)
                } catch {
                    throw SeparatorError.predict(error.localizedDescription)
                }
                guard let sources = output.featureValue(for: "sources")?.multiArrayValue else {
                    throw SeparatorError.predict("خروجی «sources» پیدا نشد")
                }
                guard sources.dataType == .float32,
                      sources.shape.count == 3,
                      sources.shape[0].intValue == 1,
                      sources.shape[1].intValue == 8,
                      sources.shape[2].intValue == L,
                      sources.count == 8 * L else {
                    throw SeparatorError.predict(
                        "ابعاد خروجی مدل باید [1, 8, \(L)] باشد؛ دریافت شد: \(sources.shape)"
                    )
                }
                let sp = sources.dataPointer.bindMemory(to: Float.self, capacity: sources.count)
                let oc = sources.strides[1].intValue
                let ot = sources.strides[2].intValue
                guard oc > 0,
                      ot > 0,
                      7 * oc + (L - 1) * ot < sources.count else {
                    throw SeparatorError.predict("ساختار حافظه خروجی مدل معتبر نیست")
                }
                for c in 0..<8 {
                    acc[c].withUnsafeMutableBufferPointer { a in
                        for t in 0..<L {
                            a[t] += sp[c * oc + t * ot] * weight[t]
                        }
                    }
                }
                vDSP_vadd(wsum, 1, weight, 1, &wsum, 1, vDSP_Length(L))
                isLast = start + L >= total
                let flush = isLast ? total - start : stride
                for stem in Stem.allCases {
                    guard let writer = writers[stem],
                          let buf = AVAudioPCMBuffer(
                            pcmFormat: writer.processingFormat,
                            frameCapacity: AVAudioFrameCount(flush)
                          ),
                          let ch = buf.floatChannelData else {
                        throw SeparatorError.predict(
                            "ساخت بافر خروجی برای \(stem.title) ناموفق بود"
                        )
                    }
                    buf.frameLength = AVAudioFrameCount(flush)
                    let a = acc[stem.modelChannel]
                    let b = acc[stem.modelChannel + 1]
                    for i in 0..<flush {
                        let w = wsum[i]
                        ch[0][i] = a[i] / w * std + mean
                        ch[1][i] = b[i] / w * std + mean
                    }
                    try writer.write(from: buf)
                }
                if !isLast {
                    let keep = L - stride
                    for c in 0..<8 {
                        acc[c].withUnsafeMutableBufferPointer { p in
                            memmove(
                                p.baseAddress!,
                                p.baseAddress! + stride,
                                keep * MemoryLayout<Float>.size
                            )
                            memset(
                                p.baseAddress! + keep,
                                0,
                                stride * MemoryLayout<Float>.size
                            )
                        }
                    }
                    wsum.withUnsafeMutableBufferPointer { p in
                        memmove(
                            p.baseAddress!,
                            p.baseAddress! + stride,
                            keep * MemoryLayout<Float>.size
                        )
                        memset(
                            p.baseAddress! + keep,
                            0,
                            stride * MemoryLayout<Float>.size
                        )
                    }
                }
            }
            progress(min(Double(start + L) / Double(total), 1.0))
            if !isLast {
                start += stride
            }
        }
        writers.removeAll()
        completed = true
        return urls
    }
}
