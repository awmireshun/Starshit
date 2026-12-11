
import AVFoundation
import Accelerate
import Combine
import Darwin

enum EngineError: LocalizedError {
    case micDenied
    case noInput
    case noProject
    case badFormat(String)
    case lowStorage
    case invalidProject(String)
    case recordingInProgress

    var errorDescription: String? {
        switch self {
        case .lowStorage:
            return "فضای خالی گوشی کمه (کمتر از ۲۰۰ مگابایت). اول فضا خالی کن."
        case .micDenied:
            return "اجازه میکروفون داده نشده. از Settings ← Starshit Music فعالش کن."
        case .noInput:
            return "ورودی میکروفون در دسترس نیست."
        case .noProject:
            return "اول یه پروژه باز کن."
        case .badFormat(let n):
            return "فرمت فایل صوتی درست نیست: \(n)"
        case .invalidProject(let reason):
            return "اطلاعات پروژه معتبر نیست: \(reason)"
        case .recordingInProgress:
            return "اول ضبط فعلی را تمام کن؛ بعد می‌توانی پروژه را عوض کنی."
        }
    }
}

struct RecordedTake {
    let asset: AudioAsset
    let clip: Clip
}

/// Multitrack playback + recording on one AVAudioEngine.
@MainActor
final class MultitrackEngine: ObservableObject {
    static let sampleRate = 44_100.0
    static let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 44_100,
        channels: 2,
        interleaved: false
    )!

    @Published private(set) var isPlaying = false
    @Published private(set) var isRecording = false
    @Published private(set) var countingIn = false
    @Published private(set) var isStartingRecording = false
    @Published private(set) var isFinalizingRecording = false
    @Published private(set) var position: Double = 0
    @Published private(set) var recordingSeconds: Double = 0
    @Published private(set) var inputLevel: Float = 0
    @Published private(set) var livePeaks: [Float] = []
    @Published private(set) var routeDescription = ""
    @Published private(set) var estimatedLatencyMs: Double = 0

    @Published var message: String?
    @Published var metronomeEnabled = false
    @Published var countInEnabled = true

    /// Called when recording ends automatically because of a system event.
    var onTakeFinished: ((RecordedTake) -> Void)?

    private let engine = AVAudioEngine()
    private let metronomeNode = AVAudioPlayerNode()
    private let clickAccent: AVAudioPCMBuffer
    private let clickNormal: AVAudioPCMBuffer

    private var project = Project(name: "")
    private var audioFolder = URL(fileURLWithPath: "/")
    private var hasProject = false

    private var nodes: [UUID: AVAudioPlayerNode] = [:]
    private var files: [UUID: AVAudioFile] = [:]

    private var timer: Timer?
    private var transportStartPos = 0.0
    private var transportPlayHost: UInt64 = 0
    private var observers: [NSObjectProtocol] = []

    private var writer: TakeWriter?
    private var takeAssetID: UUID?
    private var takeURL: URL?
    private var takeStartPos = 0.0

    private var recordingStartGeneration: UInt64 = 0
    private var finalizationTask: Task<RecordedTake?, Never>?
    private var isHandlingMediaServicesReset = false

    var durationSeconds: Double {
        Double(project.durationFrames) / Self.sampleRate
    }

    init() {
        clickAccent = Self.makeClick(frequency: 1800)
        clickNormal = Self.makeClick(frequency: 1100)

        engine.attach(metronomeNode)
        engine.connect(metronomeNode, to: engine.mainMixerNode, format: Self.format)
        metronomeNode.volume = 0.8

        observeSystemEvents()
    }

    deinit {
        for token in observers {
            NotificationCenter.default.removeObserver(token)
        }
    }

    // MARK: - Project

    func load(project newProject: Project, audioFolder newAudioFolder: URL) throws {
        guard !isRecording,
              !isFinalizingRecording,
              !isStartingRecording else {
            throw EngineError.recordingInProgress
        }

        try validate(project: newProject)
        try configureSession()

        // Validate and open all audio assets before replacing the current project.
        var newFiles: [UUID: AVAudioFile] = [:]

        for asset in newProject.assets {
            let fileURL = newAudioFolder.appendingPathComponent(asset.fileName)

            let file: AVAudioFile
            do {
                file = try AVAudioFile(forReading: fileURL)
            } catch {
                throw EngineError.badFormat(
                    "\(asset.fileName): \(error.localizedDescription)"
                )
            }

            guard file.processingFormat.sampleRate == Self.sampleRate,
                  file.processingFormat.channelCount == 2,
                  file.length >= asset.frames else {
                throw EngineError.badFormat(asset.fileName)
            }

            newFiles[asset.id] = file
        }

        let isSameProject = hasProject && self.project.id == newProject.id
        let previousPosition = position

        stopNodes()
        stopTimer()
        isPlaying = false
        engine.stop()

        for node in nodes.values {
            engine.detach(node)
        }

        nodes.removeAll(keepingCapacity: true)
        files.removeAll(keepingCapacity: true)

        var newNodes: [UUID: AVAudioPlayerNode] = [:]

        for track in newProject.tracks {
            let node = AVAudioPlayerNode()
            engine.attach(node)
            engine.connect(node, to: engine.mainMixerNode, format: Self.format)
            newNodes[track.id] = node
        }

        self.project = newProject
        self.audioFolder = newAudioFolder
        self.files = newFiles
        self.nodes = newNodes
        hasProject = true

        position = isSameProject
            ? min(max(previousPosition, 0), max(durationSeconds, 0))
            : 0

        applyMixer()
    }

    private func validate(project: Project) throws {
        guard project.bpm.isFinite,
              (40...240).contains(project.bpm) else {
            throw EngineError.invalidProject("BPM باید بین ۴۰ تا ۲۴۰ باشد")
        }

        guard (1...16).contains(project.beatsPerBar) else {
            throw EngineError.invalidProject("تعداد ضرب‌های میزان باید بین ۱ تا ۱۶ باشد")
        }

        guard project.masterVolume.isFinite,
              (0...1).contains(project.masterVolume) else {
            throw EngineError.invalidProject("صدای مستر خارج از محدوده است")
        }

        guard project.latencyOffsetMs.isFinite,
              abs(project.latencyOffsetMs) <= 1000 else {
            throw EngineError.invalidProject("تنظیم دستی تأخیر معتبر نیست")
        }

        let assetIDs = project.assets.map(\.id)
        guard Set(assetIDs).count == assetIDs.count else {
            throw EngineError.invalidProject("شناسه فایل صوتی تکراری است")
        }

        let trackIDs = project.tracks.map(\.id)
        guard Set(trackIDs).count == trackIDs.count else {
            throw EngineError.invalidProject("شناسه تراک تکراری است")
        }

        for asset in project.assets {
            guard asset.frames > 0,
                  !asset.fileName.isEmpty,
                  !asset.fileName.contains("/"),
                  !asset.fileName.contains(".."),
                  asset.latencyFrames >= 0 else {
                throw EngineError.invalidProject(
                    "مشخصات یکی از فایل‌های صوتی معتبر نیست"
                )
            }
        }

        let assets = Dictionary(
            uniqueKeysWithValues: project.assets.map { ($0.id, $0) }
        )

        for track in project.tracks {
            guard track.volume.isFinite,
                  (0...1).contains(track.volume),
                  track.pan.isFinite,
                  (-1...1).contains(track.pan) else {
                throw EngineError.invalidProject(
                    "تنظیم صدای تراک «\(track.name)» معتبر نیست"
                )
            }

            for clip in track.clips {
                guard let asset = assets[clip.assetID],
                      clip.startFrame >= 0,
                      clip.sourceOffsetFrame >= 0,
                      clip.lengthFrames > 0,
                      clip.sourceOffsetFrame <= asset.frames,
                      clip.lengthFrames <= asset.frames - clip.sourceOffsetFrame,
                      clip.startFrame <= Int64.max - clip.lengthFrames else {
                    throw EngineError.invalidProject(
                        "یکی از کلیپ‌های تراک «\(track.name)» محدوده نامعتبر دارد"
                    )
                }
            }
        }
    }

    /// Mixer-only changes when the track set and assets are unchanged.
    func apply(_ project: Project) {
        let existingTracks = Set(nodes.keys)
        let incomingTracks = Set(project.tracks.map(\.id))

        let existingAssets = Set(files.keys)
        let incomingAssets = Set(project.assets.map(\.id))

        let existingNames = Dictionary(
            uniqueKeysWithValues: self.project.assets.map { ($0.id, $0.fileName) }
        )

        let incomingNames = Dictionary(
            uniqueKeysWithValues: project.assets.map { ($0.id, $0.fileName) }
        )

        let assetsChanged =
            existingAssets != incomingAssets ||
            existingNames != incomingNames

        if existingTracks != incomingTracks || assetsChanged {
            do {
                try load(project: project, audioFolder: audioFolder)
            } catch {
                message = "به‌روزرسانی گراف صدا ناموفق بود: \(error.localizedDescription)"
            }
            return
        }

        self.project = project
        applyMixer()
    }

    private func applyMixer() {
        let anySolo = project.tracks.contains { $0.isSolo }

        for track in project.tracks {
            guard let node = nodes[track.id] else { continue }

            let audible = anySolo ? track.isSolo : !track.isMuted
            node.volume = audible ? track.volume : 0
            node.pan = track.pan
        }

        engine.mainMixerNode.outputVolume = project.masterVolume
    }

    // MARK: - Transport

    func play() throws {
        guard hasProject,
              !isRecording,
              !isFinalizingRecording,
              !isStartingRecording,
              !isPlaying else {
            return
        }

        if position >= durationSeconds {
            position = 0
        }

        _ = try startTransport(from: position, countInBeats: 0)
        isPlaying = true
        startTimer()
    }

    func pause() {
        guard isPlaying,
              !isRecording,
              !isFinalizingRecording,
              !isStartingRecording else {
            return
        }

        position = currentPosition()
        stopNodes()
        isPlaying = false
        stopTimer()
    }

    func stop() {
        if isStartingRecording {
            recordingStartGeneration &+= 1
            isStartingRecording = false
        }

        if isRecording {
            Task { @MainActor in
                _ = await self.stopRecording()
                self.stopNodes()
                self.isPlaying = false
                self.stopTimer()
                self.position = 0
            }
            return
        }

        if isFinalizingRecording, let task = finalizationTask {
            Task { @MainActor in
                _ = await task.value
                self.stopNodes()
                self.isPlaying = false
                self.stopTimer()
                self.position = 0
            }
            return
        }

        stopNodes()
        isPlaying = false
        stopTimer()
        position = 0
    }

    func seek(to seconds: Double) {
        guard !isRecording,
              !isFinalizingRecording,
              !isStartingRecording,
              seconds.isFinite else {
            return
        }

        let wasPlaying = isPlaying

        if wasPlaying {
            stopNodes()
            isPlaying = false
            stopTimer()
        }

        position = min(max(seconds, 0), max(durationSeconds, 0))

        if wasPlaying {
            do {
                try play()
            } catch {
                message = "ادامه پخش ناموفق بود: \(error.localizedDescription)"
            }
        }
    }

    /// Starts every track node and the metronome at one common host time.
    private func startTransport(
        from pos: Double,
        countInBeats: Int
    ) throws -> UInt64 {
        try configureSession()

        if !engine.isRunning {
            engine.prepare()
            try engine.start()
        }

        let sr = Self.sampleRate

        guard project.bpm.isFinite,
              project.bpm > 0,
              (1...16).contains(project.beatsPerBar),
              pos.isFinite,
              pos >= 0 else {
            throw EngineError.invalidProject("مقادیر زمان‌بندی پروژه معتبر نیستند")
        }

        let beat = 60.0 / project.bpm
        let lead = 0.2
        let now = mach_absolute_time()

        let tMetronome = now + AVAudioTime.hostTime(forSeconds: lead)
        let countInSeconds = Double(countInBeats) * beat
        let tPlay = tMetronome + AVAudioTime.hostTime(forSeconds: countInSeconds)
        let posFrames = Int64(pos * sr)

        // 1. Clips
        for track in project.tracks {
            guard let node = nodes[track.id] else { continue }

            node.stop()

            for clip in track.clips {
                guard let file = files[clip.assetID] else { continue }

                var fileStart = project.effectiveOffsetFrames(for: clip)
                var timelineStart = clip.startFrame
                var clipLength = clip.lengthFrames

                // Correctly trim the clip when its source offset is negative.
                if fileStart < 0 {
                    let skippedFrames = -fileStart
                    timelineStart += skippedFrames
                    clipLength -= skippedFrames
                    fileStart = 0
                }

                guard clipLength > 0,
                      fileStart < file.length else {
                    continue
                }

                var length = min(clipLength, file.length - fileStart)

                guard length > 0,
                      timelineStart + length > posFrames else {
                    continue
                }

                let skip = max(0, posFrames - timelineStart)
                fileStart += skip
                length -= skip

                guard length > 0 else { continue }

                let delay = max(0, timelineStart - posFrames)

                node.scheduleSegment(
                    file,
                    startingFrame: fileStart,
                    frameCount: AVAudioFrameCount(length),
                    at: AVAudioTime(
                        sampleTime: delay,
                        atRate: sr
                    ),
                    completionHandler: nil
                )
            }

            node.play(at: AVAudioTime(hostTime: tPlay))
        }

        // 2. Metronome / count-in
        metronomeNode.stop()

        if metronomeEnabled || countInBeats > 0 {
            for i in 0..<countInBeats {
                metronomeNode.scheduleBuffer(
                    i == 0 ? clickAccent : clickNormal,
                    at: AVAudioTime(
                        sampleTime: AVAudioFramePosition(Double(i) * beat * sr),
                        atRate: sr
                    ),
                    options: [],
                    completionHandler: nil
                )
            }

            if metronomeEnabled {
                let first = Int((pos / beat).rounded(.up))
                let count = min(Int(600 / beat), 4000)

                for k in first..<(first + count) {
                    let t = countInSeconds + Double(k) * beat - pos

                    let buffer = (k % project.beatsPerBar == 0)
                        ? clickAccent
                        : clickNormal

                    metronomeNode.scheduleBuffer(
                        buffer,
                        at: AVAudioTime(
                            sampleTime: AVAudioFramePosition(t * sr),
                            atRate: sr
                        ),
                        options: [],
                        completionHandler: nil
                    )
                }
            }

            metronomeNode.play(at: AVAudioTime(hostTime: tMetronome))
        }

        transportStartPos = pos
        transportPlayHost = tPlay

        return tPlay
    }

    private func stopNodes() {
        for node in nodes.values {
            node.stop()
        }
        metronomeNode.stop()
    }

    private func currentPosition() -> Double {
        let now = AVAudioTime.seconds(forHostTime: mach_absolute_time())
        let t0 = AVAudioTime.seconds(forHostTime: transportPlayHost)
        return transportStartPos + max(0, now - t0)
    }

    private func startTimer() {
        timer?.invalidate()

        timer = Timer.scheduledTimer(
            withTimeInterval: 1.0 / 30.0,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor in
                self?.tick()
            }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func tick() {
        guard isPlaying else { return }

        let now = AVAudioTime.seconds(forHostTime: mach_absolute_time())
        let t0 = AVAudioTime.seconds(forHostTime: transportPlayHost)

        countingIn = isRecording && now < t0
        position = transportStartPos + max(0, now - t0)

        if isRecording {
            recordingSeconds = max(0, now - t0)
            updateMeters()

            if let take = writer, take.writeFailures > 0 {
                Task { @MainActor in
                    _ = await self.stopRecording()
                }
            }
        } else if position >= durationSeconds + 0.05 {
            stopNodes()
            isPlaying = false
            stopTimer()
            position = 0
        }
    }

    // MARK: - Recording

    func startRecording() async throws {
        guard hasProject else {
            throw EngineError.noProject
        }

        guard !isRecording,
              !isStartingRecording,
              !isFinalizingRecording else {
            return
        }

        recordingStartGeneration &+= 1
        let generation = recordingStartGeneration
        isStartingRecording = true

        defer {
            if generation == recordingStartGeneration {
                isStartingRecording = false
            }
        }

        let session = AVAudioSession.sharedInstance()

        if session.recordPermission != .granted {
            let ok = await withCheckedContinuation {
                (cont: CheckedContinuation<Bool, Never>) in
                session.requestRecordPermission {
                    cont.resume(returning: $0)
                }
            }

            guard ok else {
                throw EngineError.micDenied
            }
        }

        guard generation == recordingStartGeneration else {
            return
        }

        guard hasProject else {
            throw EngineError.noProject
        }

        try ensureFreeSpace()
        try configureSession()

        let input = engine.inputNode
        let hw = input.inputFormat(forBus: 0)

        guard hw.sampleRate > 0,
              hw.channelCount > 0 else {
            throw EngineError.noInput
        }

        refreshRoute(session)

        if engine.isRunning {
            engine.stop()
            input.removeTap(onBus: 0)
        }

        let id = UUID()
        let url = audioFolder.appendingPathComponent("rec-\(id.uuidString).caf")

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: Self.sampleRate,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: true
        ]

        let file: AVAudioFile

        do {
            file = try AVAudioFile(
                forWriting: url,
                settings: settings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
        } catch {
            throw EngineError.badFormat(error.localizedDescription)
        }

        guard let converter = AVAudioConverter(
            from: hw,
            to: Self.format
        ) else {
            try? FileManager.default.removeItem(at: url)
            throw EngineError.badFormat("sample-rate converter unavailable")
        }

        let take = TakeWriter(
            file: file,
            converter: converter,
            hwRate: hw.sampleRate
        )

        guard take.isPoolReady else {
            try? FileManager.default.removeItem(at: url)
            throw EngineError.noInput
        }

        guard generation == recordingStartGeneration else {
            try? FileManager.default.removeItem(at: url)
            return
        }

        let startPos = position
        let beats = countInEnabled ? project.beatsPerBar : 0

        let tPlay: UInt64

        input.installTap(
            onBus: 0,
            bufferSize: 2048,
            format: hw,
            block: take.tapBlock()
        )

        do {
            tPlay = try startTransport(
                from: startPos,
                countInBeats: beats
            )
        } catch {
            input.removeTap(onBus: 0)
            _ = await take.finish()
            try? FileManager.default.removeItem(at: url)
            throw error
        }

        guard generation == recordingStartGeneration else {
            input.removeTap(onBus: 0)
            stopNodes()
            _ = await take.finish()
            try? FileManager.default.removeItem(at: url)
            return
        }

        let tStart = AVAudioTime.seconds(forHostTime: tPlay)
        take.setStart(hostSeconds: tStart)

        writer = take
        takeAssetID = id
        takeURL = url
        takeStartPos = startPos

        livePeaks = []
        inputLevel = 0
        recordingSeconds = 0

        isRecording = true
        isPlaying = true

        startTimer()
    }

    /// Concurrent callers share one finalization result; only the initiating
    /// caller publishes the completed Take.
    func stopRecording() async -> RecordedTake? {
        if let existing = finalizationTask {
            return await existing.value
        }

        guard isRecording || writer != nil else {
            return nil
        }

        let task = Task<RecordedTake?, Never> { @MainActor in
            await self.performStopRecording()
        }

        finalizationTask = task
        let result = await task.value
        finalizationTask = nil

        if let result, !isHandlingMediaServicesReset {
            onTakeFinished?(result)
        }

        return result
    }

    private func performStopRecording() async -> RecordedTake? {
        guard let take = writer,
              let id = takeAssetID,
              let url = takeURL else {
            isRecording = false
            isFinalizingRecording = false
            return nil
        }

        isFinalizingRecording = true
        isRecording = false
        isPlaying = false
        countingIn = false
        inputLevel = 0

        engine.inputNode.removeTap(onBus: 0)

        stopNodes()
        stopTimer()

        let startPosition = takeStartPos
        let result = await take.finish()

        writer = nil
        takeAssetID = nil
        takeURL = nil
        isFinalizingRecording = false
        position = startPosition

        guard result.framesWritten > Int64(Self.sampleRate * 0.2) else {
            try? FileManager.default.removeItem(at: url)

            message = result.isIncomplete
                ? "ضبط ذخیره نشد (خطای نوشتن فایل: \(result.firstError ?? "نامشخص")). فضای ذخیره‌سازی را بررسی کن."
                : "ضبط خیلی کوتاه بود و ذخیره نشد."

            return nil
        }

        if result.isIncomplete {
            message = "هشدار: این Take ناقص است (\(result.firstError ?? "خطای نوشتن")). برای جلوگیری از فشرده‌شدن زمان، ضبط متوقف شد."
        }

        let asset = AudioAsset(
            id: id,
            fileName: url.lastPathComponent,
            frames: result.framesWritten,
            isRecording: true,
            latencyFrames: 0
        )

        let clip = Clip(
            assetID: id,
            startFrame: Int64(startPosition * Self.sampleRate),
            sourceOffsetFrame: 0,
            lengthFrames: result.framesWritten
        )

        return RecordedTake(asset: asset, clip: clip)
    }

    private static func normalizedLevel(_ v: Float) -> Float {
        let db = 20 * log10(max(v, 1e-5))
        return min(max((db + 60) / 60, 0), 1)
    }

    /// Polled from the UI timer.
    private func updateMeters() {
        guard let take = writer else { return }

        let m = take.drainMeter()
        inputLevel = Self.normalizedLevel(m.rms)

        guard !countingIn else { return }

        livePeaks.append(Self.normalizedLevel(m.peak))

        if livePeaks.count > 400 {
            livePeaks.removeFirst(livePeaks.count - 400)
        }
    }

    private func ensureFreeSpace() throws {
        let values = try? audioFolder.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey]
        )

        if let free = values?.volumeAvailableCapacityForImportantUsage,
           free < 200_000_000 {
            throw EngineError.lowStorage
        }
    }

    // MARK: - Session, interruptions, route changes

    private func configureSession() throws {
        let session = AVAudioSession.sharedInstance()

        try session.setCategory(
            .playAndRecord,
            mode: .default,
            options: [.defaultToSpeaker, .allowBluetoothA2DP]
        )

        try session.setPreferredSampleRate(Self.sampleRate)
        try session.setPreferredIOBufferDuration(0.005)
        try session.setActive(true)

        refreshRoute(session)
    }

    private func refreshRoute(_ session: AVAudioSession) {
        estimatedLatencyMs = (
            session.inputLatency +
            session.outputLatency +
            session.ioBufferDuration
        ) * 1000

        let input = session.currentRoute.inputs.first?.portName ?? "—"
        let output = session.currentRoute.outputs.first?.portName ?? "—"

        routeDescription = "ورودی: \(input) · خروجی: \(output)"

        let bluetooth: [AVAudioSession.Port] = [
            .bluetoothA2DP,
            .bluetoothLE,
            .bluetoothHFP
        ]

        if let port = session.currentRoute.outputs.first?.portType,
           bluetooth.contains(port) {
            message = "خروجی بلوتوث تأخیر زیادی دارد. برای ضبط از هدفون سیمی استفاده کن."
        }
    }

    private func observeSystemEvents() {
        let center = NotificationCenter.default

        observers.append(
            center.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: nil,
                queue: .main
            ) { [weak self] note in
                let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                let began = raw.flatMap(
                    AVAudioSession.InterruptionType.init(rawValue:)
                ) == .began

                Task { @MainActor in
                    await self?.handleInterruption(began: began)
                }
            }
        )

        observers.append(
            center.addObserver(
                forName: AVAudioSession.routeChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] note in
                let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt

                Task { @MainActor in
                    await self?.handleRouteChange(reasonRaw: raw)
                }
            }
        )

        observers.append(
            center.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: engine,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    await self?.pauseOrFinish(reason: "تنظیمات صدای دستگاه عوض شد")
                }
            }
        )

        observers.append(
            center.addObserver(
                forName: AVAudioSession.mediaServicesWereResetNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    await self?.handleMediaServicesReset()
                }
            }
        )
    }

    private func handleInterruption(began: Bool) async {
        if began {
            await pauseOrFinish(
                reason: "یک تماس یا برنامه دیگر صدا را قطع کرد"
            )
        } else {
            do {
                try AVAudioSession.sharedInstance().setActive(true)
                refreshRoute(AVAudioSession.sharedInstance())
                message = "قطع صدا تمام شد. دوباره پخش یا ضبط کن."
            } catch {
                message = "قطع صدا تمام شد، اما فعال‌سازی مجدد جلسه صدا ناموفق بود: \(error.localizedDescription)"
            }
        }
    }

    private func handleRouteChange(reasonRaw: UInt?) async {
        let reason = reasonRaw.flatMap(
            AVAudioSession.RouteChangeReason.init(rawValue:)
        )

        let session = AVAudioSession.sharedInstance()
        refreshRoute(session)

        switch reason {
        case .oldDeviceUnavailable:
            await pauseOrFinish(reason: "خروجی یا ورودی صدا جدا شد")

        case .newDeviceAvailable:
            if isStartingRecording {
                recordingStartGeneration &+= 1
                isStartingRecording = false
            }

            if isRecording {
                let hwIn = engine.inputNode.inputFormat(forBus: 0)

                if hwIn.sampleRate <= 0 || hwIn.channelCount == 0 {
                    await pauseOrFinish(reason: "ورودی میکروفون در دسترس نیست")
                } else {
                    await pauseOrFinish(reason: "مسیر ورودی صدا عوض شد")
                }
            }

        case .categoryChange, .override, .routeConfigurationChange:
            if isRecording || isPlaying {
                await pauseOrFinish(reason: "مسیر یا دسته‌بندی صدا عوض شد")
            }

        default:
            break
        }
    }

    private func handleMediaServicesReset() async {
        isHandlingMediaServicesReset = true
        defer { isHandlingMediaServicesReset = false }

        if isStartingRecording {
            recordingStartGeneration &+= 1
            isStartingRecording = false
        }

        var finished: RecordedTake?

        // Include an already-running finalization task. It may have finished
        // writing but not yet returned its Take to the initiating caller.
        if isRecording || writer != nil || finalizationTask != nil {
            finished = await stopRecording()
        }

        stopNodes()
        isPlaying = false
        stopTimer()
        engine.stop()

        do {
            try configureSession()

            if hasProject {
                try load(project: project, audioFolder: audioFolder)
            }

            message = finished != nil
                ? "سرویس صدای سیستم ریست شد؛ ضبط تا همین‌جا ذخیره شد. دوباره پخش یا ضبط کن."
                : "سرویس صدای سیستم ریست شد. گراف صدا بازسازی شد؛ دوباره پخش یا ضبط کن."
        } catch {
            message = "سرویس صدای سیستم ریست شد و بازیابی ناموفق بود: \(error.localizedDescription)"
        }

        // Publish the Take only after the audio graph has been rebuilt.
        if let finished {
            onTakeFinished?(finished)
        }
    }

    private func pauseOrFinish(reason: String) async {
        if isStartingRecording {
            recordingStartGeneration &+= 1
            isStartingRecording = false
        }

        if isRecording || writer != nil {
            if await stopRecording() != nil {
                message = reason + "؛ ضبط تا همین‌جا ذخیره شد."
            } else {
                message = reason
            }
        } else if isPlaying {
            pause()
            message = reason
        }
    }

    // MARK: - Metronome click

    private static func makeClick(frequency: Double) -> AVAudioPCMBuffer {
        let frames = AVAudioFrameCount(0.03 * sampleRate)

        let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: frames
        )!

        buffer.frameLength = frames

        let channels = buffer.floatChannelData!

        for i in 0..<Int(frames) {
            let t = Double(i) / sampleRate
            let value = Float(
                sin(2 * Double.pi * frequency * t) *
                exp(-t * 120) *
                0.9
            )

            channels[0][i] = value
            channels[1][i] = value
        }

        return buffer
    }
}
