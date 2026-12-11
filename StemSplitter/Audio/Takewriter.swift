
import AVFoundation
import Accelerate
import Foundation

struct TakeFinishResult {
    let framesWritten: Int64
    let isIncomplete: Bool
    let firstError: String?
}

struct TakeMeter {
    let rms: Float
    let peak: Float
}

/// Writes microphone buffers in order, converts them to 44.1 kHz stereo,
/// and keeps file I/O and conversion off the audio callback thread.
final class TakeWriter: @unchecked Sendable {

    private static let slotCount = 64
    private static let slotCapacity: AVAudioFrameCount = 4096

    private let condition = NSCondition()
    private let queue = DispatchQueue(
        label: "com.starshitmusic.take-writer",
        qos: .userInitiated
    )

    private let converter: AVAudioConverter
    private let inputFormat: AVAudioFormat
    private let outputFormat: AVAudioFormat
    private let hwRate: Double

    private var file: AVAudioFile?

    private var inputSlots: [AVAudioPCMBuffer] = []
    private var slotInUse: [Bool] = []

    private var accepting = true
    private var startHostSeconds: Double?

    private var finishStarted = false
    private var finishResult: TakeFinishResult?
    private var finishWaiters: [CheckedContinuation<TakeFinishResult, Never>] = []

    private var writtenFrames: Int64 = 0
    private var failureCount = 0
    private var firstErrorMessage: String?
    private var incomplete = false

    private var meterRMS: Float = 0
    private var meterPeak: Float = 0

    var isPoolReady: Bool {
        condition.lock()
        defer { condition.unlock() }
        return inputSlots.count == Self.slotCount &&
            inputSlots.allSatisfy { $0.frameCapacity >= Self.slotCapacity }
    }

    var framesWritten: Int64 {
        condition.lock()
        defer { condition.unlock() }
        return writtenFrames
    }

    var writeFailures: Int {
        condition.lock()
        defer { condition.unlock() }
        return failureCount
    }

    var firstWriteError: String? {
        condition.lock()
        defer { condition.unlock() }
        return firstErrorMessage
    }

    init(
        file: AVAudioFile,
        converter: AVAudioConverter,
        hwRate: Double
    ) {
        self.file = file
        self.converter = converter
        self.inputFormat = converter.inputFormat
        self.outputFormat = converter.outputFormat
        self.hwRate = hwRate

        for _ in 0..<Self.slotCount {
            if let buffer = AVAudioPCMBuffer(
                pcmFormat: converter.inputFormat,
                frameCapacity: Self.slotCapacity
            ) {
                inputSlots.append(buffer)
                slotInUse.append(false)
            }
        }
    }

    // MARK: - Recording start

    func setStart(hostSeconds: Double) {
        condition.lock()
        startHostSeconds = hostSeconds
        condition.unlock()
    }

    // MARK: - Audio input

    func tapBlock() -> AVAudioNodeTapBlock {
        return { [weak self] buffer, when in
            self?.receive(buffer, when: when)
        }
    }

    private func receive(
        _ source: AVAudioPCMBuffer,
        when: AVAudioTime
    ) {
        condition.lock()

        guard accepting,
              !finishStarted,
              let start = startHostSeconds,
              when.isHostTimeValid,
              source.frameLength > 0 else {
            condition.unlock()
            return
        }

        let timestamp = AVAudioTime.seconds(
            forHostTime: when.hostTime
        )

        let skippedFrames = timestamp < start
            ? Int(ceil((start - timestamp) * inputFormat.sampleRate))
            : 0

        guard skippedFrames < Int(source.frameLength) else {
            condition.unlock()
            return
        }

        guard source.format.sampleRate == inputFormat.sampleRate,
              source.format.channelCount == inputFormat.channelCount,
              source.format.commonFormat == inputFormat.commonFormat,
              source.format.isInterleaved == inputFormat.isInterleaved else {
            registerFailureLocked("فرمت ورودی میکروفون تغییر کرد.")
            condition.unlock()
            return
        }

        guard source.frameLength <= Self.slotCapacity else {
            registerFailureLocked("بافر ورودی از ظرفیت مجاز بزرگ‌تر است.")
            condition.unlock()
            return
        }

        guard let index = slotInUse.firstIndex(of: false) else {
            registerFailureLocked(
                "سرعت پردازش ضبط از سرعت ورود صدا کمتر شد."
            )
            condition.unlock()
            return
        }

        slotInUse[index] = true

        let destination = inputSlots[index]

        guard copyBuffer(
            source,
            into: destination,
            skippingFrames: skippedFrames
        ) else {
            slotInUse[index] = false
            registerFailureLocked("کپی بافر ورودی ناموفق بود.")
            condition.unlock()
            return
        }

        updateMeterLocked(source, skippingFrames: skippedFrames)

        // Enqueue while holding the same lock used by finish().
        // This preserves the exact order in which buffers are accepted.
        queue.async { [weak self] in
            self?.processSlot(index)
        }

        condition.unlock()
    }

    private func copyBuffer(
        _ source: AVAudioPCMBuffer,
        into destination: AVAudioPCMBuffer,
        skippingFrames: Int
    ) -> Bool {

        let sourceList = UnsafeMutableAudioBufferListPointer(
            source.mutableAudioBufferList
        )

        let destinationList = UnsafeMutableAudioBufferListPointer(
            destination.mutableAudioBufferList
        )

        guard sourceList.count == destinationList.count,
              skippingFrames >= 0,
              skippingFrames < Int(source.frameLength) else {
            return false
        }

        let sourceFrames = Int(source.frameLength)
        let framesToCopy = sourceFrames - skippingFrames

        for index in 0..<sourceList.count {
            let sourceBuffer = sourceList[index]
            let destinationBuffer = destinationList[index]

            let byteCount = Int(sourceBuffer.mDataByteSize)

            guard byteCount > 0,
                  byteCount % sourceFrames == 0,
                  let sourceData = sourceBuffer.mData,
                  let destinationData = destinationBuffer.mData else {
                return false
            }

            let bytesPerFrame = byteCount / sourceFrames
            let sourceOffset = skippingFrames * bytesPerFrame
            let copyByteCount = framesToCopy * bytesPerFrame

            guard copyByteCount > 0,
                  copyByteCount <= Int(destinationBuffer.mDataByteSize) else {
                return false
            }

            memcpy(
                destinationData,
                sourceData.advanced(by: sourceOffset),
                copyByteCount
            )

            destinationList[index].mDataByteSize = UInt32(copyByteCount)
        }

        destination.frameLength = AVAudioFrameCount(framesToCopy)
        return true
    }

    private func updateMeterLocked(
        _ buffer: AVAudioPCMBuffer,
        skippingFrames: Int
    ) {
        guard buffer.format.commonFormat == .pcmFormatFloat32,
              let channels = buffer.floatChannelData else {
            return
        }

        let count = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)

        guard count > 0, channelCount > 0 else {
            return
        }

        var sumSquares: Double = 0
        var peak: Float = 0
        var samples = 0

        for channel in 0..<channelCount {
            for frame in skippingFrames..<count {
                let value = channels[channel][frame]
                let magnitude = abs(value)

                peak = max(peak, magnitude)
                sumSquares += Double(value * value)
                samples += 1
            }
        }

        guard samples > 0 else { return }

        let rms = Float(
            sqrt(sumSquares / Double(samples))
        )

        meterRMS = max(meterRMS, rms)
        meterPeak = max(meterPeak, peak)
    }

    // MARK: - Conversion and writing

    private func processSlot(_ index: Int) {
        let input = inputSlots[index]

        do {
            guard let file else {
                throw WriterError.fileUnavailable
            }

            let ratio = outputFormat.sampleRate / inputFormat.sampleRate

            let capacity = AVAudioFrameCount(
                ceil(Double(input.frameLength) * ratio) + 256
            )

            guard let output = AVAudioPCMBuffer(
                pcmFormat: outputFormat,
                frameCapacity: max(capacity, 512)
            ) else {
                throw WriterError.bufferAllocation
            }

            var suppliedInput = false
            var conversionError: NSError?

            let status = converter.convert(
                to: output,
                error: &conversionError
            ) { _, inputStatus in

                if !suppliedInput {
                    suppliedInput = true
                    inputStatus.pointee = .haveData
                    return input
                }

                inputStatus.pointee = .noDataNow
                return nil
            }

            if let conversionError {
                throw conversionError
            }

            if status == .error {
                throw WriterError.conversionFailed
            }

            if output.frameLength > 0 {
                try file.write(from: output)

                condition.lock()
                writtenFrames += Int64(output.frameLength)
                condition.unlock()
            }

        } catch {
            condition.lock()
            registerFailureLocked(error.localizedDescription)
            condition.unlock()
        }

        condition.lock()
        slotInUse[index] = false
        condition.unlock()
    }

    // MARK: - Meter

    func drainMeter() -> TakeMeter {
        condition.lock()
        defer { condition.unlock() }

        let result = TakeMeter(
            rms: meterRMS,
            peak: meterPeak
        )

        meterRMS = 0
        meterPeak = 0

        return result
    }

    // MARK: - Failure handling

    private func registerFailureLocked(_ message: String) {
        failureCount += 1
        incomplete = true
        accepting = false

        if firstErrorMessage == nil {
            firstErrorMessage = message
        }
    }

    // MARK: - Finalization

    func finish() async -> TakeFinishResult {
        await withCheckedContinuation { continuation in

            condition.lock()

            if let result = finishResult {
                condition.unlock()
                continuation.resume(returning: result)
                return
            }

            finishWaiters.append(continuation)

            guard !finishStarted else {
                condition.unlock()
                return
            }

            finishStarted = true
            accepting = false

            condition.unlock()

            // This block runs after every buffer previously accepted
            // by receive(), because both operations use the same serial queue.
            queue.async { [self] in
                finalizeOnQueue()
            }
        }
    }

    private func finalizeOnQueue() {
        flushConverter()

        condition.lock()
        file = nil

        let result = TakeFinishResult(
            framesWritten: writtenFrames,
            isIncomplete: incomplete,
            firstError: firstErrorMessage
        )

        finishResult = result
        let waiters = finishWaiters
        finishWaiters.removeAll()

        condition.unlock()

        for waiter in waiters {
            waiter.resume(returning: result)
        }
    }

    private func flushConverter() {
        guard let file else { return }

        // Keep requesting output until the converter explicitly confirms
        // end-of-stream. A temporarily empty output buffer is not proof that
        // the resampler has emitted its complete tail.
        var reachedEndOfStream = false

        for _ in 0..<32 {
            guard let output = AVAudioPCMBuffer(
                pcmFormat: outputFormat,
                frameCapacity: 8192
            ) else {
                condition.lock()
                registerFailureLocked("ساخت بافر نهایی تبدیل صدا ناموفق بود.")
                condition.unlock()
                return
            }

            var conversionError: NSError?

            let status = converter.convert(
                to: output,
                error: &conversionError
            ) { _, inputStatus in
                inputStatus.pointee = .endOfStream
                return nil
            }

            if let conversionError {
                condition.lock()
                registerFailureLocked(conversionError.localizedDescription)
                condition.unlock()
                return
            }

            if status == .error {
                condition.lock()
                registerFailureLocked("تبدیل نهایی صدای ضبط‌شده ناموفق بود.")
                condition.unlock()
                return
            }

            if output.frameLength > 0 {
                do {
                    try file.write(from: output)

                    condition.lock()
                    writtenFrames += Int64(output.frameLength)
                    condition.unlock()

                } catch {
                    condition.lock()
                    registerFailureLocked(error.localizedDescription)
                    condition.unlock()
                    return
                }
            }

            if status == .endOfStream {
                reachedEndOfStream = true
                break
            }
        }

        if !reachedEndOfStream {
            condition.lock()
            registerFailureLocked("پایان تبدیل نهایی صدای ضبط‌شده تأیید نشد.")
            condition.unlock()
        }
    }

    private enum WriterError: LocalizedError {
        case fileUnavailable
        case bufferAllocation
        case conversionFailed

        var errorDescription: String? {
            switch self {
            case .fileUnavailable:
                return "فایل ضبط در دسترس نیست."
            case .bufferAllocation:
                return "ساخت بافر پردازش صدا ناموفق بود."
            case .conversionFailed:
                return "تبدیل صدای میکروفون ناموفق بود."
            }
        }
    }
}
