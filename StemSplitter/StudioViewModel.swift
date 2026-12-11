
import SwiftUI

/// Owns the open project, keeps the audio engine in sync with it and autosaves.
@MainActor
final class StudioViewModel: ObservableObject {
    @Published private(set) var project: Project?
    @Published private(set) var peaks: [UUID: [Float]] = [:]
    @Published var errorMessage: String?
    @Published private(set) var mixdownURL: URL?
    @Published private(set) var isExportingMixdown = false
    private var mixdownGeneration: UInt64 = 0

    let engine = MultitrackEngine()
    private let store = ProjectStore.shared
    private var saveTask: Task<Void, Never>?

    private static let stemColors: [Stem: UInt32] = [
        .vocals: 0xF66C3F,
        .drums: 0xE42721,
        .bass: 0xB3261E,
        .other: 0xFF9A3C
    ]

    private static let takeColors: [UInt32] = [
        0xFFFCFD, 0xFFB36B, 0xFF7A7A, 0xFFD9A0
    ]

    init() {
        engine.onTakeFinished = { [weak self] take in
            self?.add(take: take)
        }
    }

    // MARK: Opening projects

    func createProject(name: String, stemURLs: [Stem: URL]) throws {
        try flushPendingSave()
        let p = try store.createProject(
            name: name.isEmpty ? "Untitled" : name
        )

        do {
            var completed = p

            for stem in Stem.allCases {
                guard let url = stemURLs[stem] else { continue }

                let asset = try store.importAudio(
                    from: url,
                    projectID: completed.id
                )

                completed.assets.append(asset)

                let clip = Clip(
                    assetID: asset.id,
                    startFrame: 0,
                    lengthFrames: asset.frames
                )

                completed.tracks.append(
                    Track(
                        name: stem.title,
                        kind: .stem,
                        colorHex: Self.stemColors[stem] ?? 0xE42721,
                        clips: [clip]
                    )
                )
            }

            try store.save(completed)
            try open(completed)
        } catch {
            try? store.deleteProjectFiles(p.id)
            throw error
        }
    }

    func open(_ p: Project) throws {
        let target: Project

        if let current = project, current.id == p.id {
            // Reopening the active project must preserve its newest in-memory edits.
            target = current
        } else {
            // Always flush the current project, even if its debounce task already
            // failed or completed, before switching away from it.
            try flushPendingSave()

            // The home-screen library is a snapshot. Reload the selected project
            // from disk so a stale list entry can never overwrite newer saved data.
            let projectURL = store.folder(for: p.id)
                .appendingPathComponent("project.json")
            target = try store.load(url: projectURL)
        }

        try engine.load(
            project: target,
            audioFolder: store.audioFolder(for: target.id)
        )
        if project?.id != target.id {
            peaks.removeAll()
        }
        invalidateMixdown()
        project = target
        loadPeaks()
    }

    func stopEverything() async {
        // stopRecording() joins an in-flight finalization task as well as
        // starting a new one. Do not leave a previous Take writing while
        // the next song/project is being opened.
        if engine.isRecording || engine.isFinalizingRecording {
            _ = await engine.stopRecording()
        }

        engine.stop()
    }

    /// Stop transport and finalize any active Take before iOS suspends the app.
    func prepareForBackground() async {
        await stopEverything()
        saveImmediately()
    }

    // MARK: Transport

    func togglePlay() {
        do {
            if engine.isPlaying {
                engine.pause()
            } else {
                try engine.play()
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func toggleRecord() {
        guard !engine.isStartingRecording else { return }

        Task {
            do {
                if engine.isRecording {
                    _ = await engine.stopRecording()
                } else {
                    try await engine.startRecording()
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: Mixer

    func setVolume(_ id: UUID, _ value: Float) {
        updateTrack(id) { $0.volume = value }
    }

    func setPan(_ id: UUID, _ value: Float) {
        updateTrack(id) { $0.pan = value }
    }

    func toggleMute(_ id: UUID) {
        updateTrack(id) { $0.isMuted.toggle() }
    }

    func toggleSolo(_ id: UUID) {
        updateTrack(id) { $0.isSolo.toggle() }
    }

    func rename(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(
            in: .whitespacesAndNewlines
        )

        guard !trimmed.isEmpty else { return }

        updateTrack(id) { $0.name = trimmed }
    }

    func setMaster(_ value: Float) {
        mutate { $0.masterVolume = value }
    }

    func setBPM(_ value: Double) {
        mutate { $0.bpm = value }
    }

    func setLatencyOffset(_ ms: Double) {
        mutate { $0.latencyOffsetMs = ms }
    }

    /// Imports an audio file, normalizes it to the studio format and adds it as a new track.
    func addAudioTrack(from url: URL) {
        guard let current = project else { return }
        let targetProjectID = current.id
        guard !engine.isRecording,
              !engine.isStartingRecording,
              !engine.isFinalizingRecording else {
            errorMessage = "قبل از افزودن ترک، ضبط فعلی را تمام کن."
            return
        }

        Task { @MainActor in
            let accessed = url.startAccessingSecurityScopedResource()
            defer {
                if accessed {
                    url.stopAccessingSecurityScopedResource()
                }
            }

            let normalizedURL = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension("wav")
            var importedURL: URL?

            do {
                let audio = try await Task.detached(priority: .userInitiated) {
                    try Separator.decode(url: url)
                }.value

                try Separator.writeWAV(
                    left: audio.left,
                    right: audio.right,
                    url: normalizedURL
                )
                defer {
                    try? FileManager.default.removeItem(at: normalizedURL)
                }

                // Decoding runs off the main actor. Re-read the project after
                // the await so edits made during decoding are not overwritten.
                guard let latest = project,
                      latest.id == targetProjectID else {
                    errorMessage = "پروژه هنگام پردازش فایل عوض شد؛ فایل اضافه نشد."
                    return
                }

                let asset = try store.importAudio(
                    from: normalizedURL,
                    projectID: targetProjectID
                )
                let destination = store.audioFolder(for: targetProjectID)
                    .appendingPathComponent(asset.fileName)
                importedURL = destination

                var updated = latest
                updated.assets.append(asset)
                updated.tracks.append(
                    Track(
                        name: url.deletingPathExtension().lastPathComponent,
                        kind: .stem,
                        colorHex: 0x7B8DA6,
                        clips: [
                            Clip(
                                assetID: asset.id,
                                startFrame: 0,
                                lengthFrames: asset.frames
                            )
                        ]
                    )
                )

                // Cancel the previous debounce before committing the new snapshot.
                // Persist first so a storage error cannot leave the live graph ahead
                // of the project file on disk.
                saveTask?.cancel()
                saveTask = nil

                do {
                    try store.save(updated)
                } catch {
                    scheduleSave()
                    throw error
                }

                do {
                    try engine.load(
                        project: updated,
                        audioFolder: store.audioFolder(for: updated.id)
                    )
                } catch {
                    do {
                        // load(project:) validates and opens every file before it
                        // replaces the current graph, so a failed load leaves the
                        // previous graph active. Restore the matching disk snapshot.
                        try store.save(latest)
                    } catch let rollbackError {
                        // Keep retrying the previous in-memory project rather than
                        // silently leaving disk and the open project out of sync.
                        scheduleSave()
                        throw NSError(
                            domain: "StudioViewModel.AudioImport",
                            code: 2,
                            userInfo: [
                                NSLocalizedDescriptionKey:
                                    "افزودن فایل ناموفق بود: \(error.localizedDescription). " +
                                    "بازگردانی فایل پروژه هم ناموفق بود: \(rollbackError.localizedDescription)"
                            ]
                        )
                    }
                    throw error
                }

                invalidateMixdown()
                project = updated
                errorMessage = nil
                loadPeaks()
            } catch {
                if let importedURL {
                    try? FileManager.default.removeItem(at: importedURL)
                }
                errorMessage = "افزودن فایل صوتی ناموفق بود: \(error.localizedDescription)"
            }
        }
    }

    /// Updates a clip's timeline position and source range, expressed in seconds.
    func updateClip(
        trackID: UUID,
        clipID: UUID,
        startSeconds: Double,
        sourceOffsetSeconds: Double,
        lengthSeconds: Double
    ) {
        guard !engine.isRecording,
              !engine.isStartingRecording,
              !engine.isFinalizingRecording,
              !engine.isPlaying else {
            errorMessage = "برای ویرایش کلیپ، پخش و ضبط را متوقف کن."
            return
        }
        guard var current = project,
              let trackIndex = current.tracks.firstIndex(where: { $0.id == trackID }),
              let clipIndex = current.tracks[trackIndex].clips.firstIndex(where: { $0.id == clipID }),
              let asset = current.asset(current.tracks[trackIndex].clips[clipIndex].assetID),
              startSeconds.isFinite, sourceOffsetSeconds.isFinite, lengthSeconds.isFinite,
              startSeconds >= 0, sourceOffsetSeconds >= 0, lengthSeconds > 0,
              startSeconds <= Double(Int64.max) / Project.sampleRate,
              sourceOffsetSeconds <= Double(Int64.max) / Project.sampleRate,
              lengthSeconds <= Double(Int64.max) / Project.sampleRate else {
            errorMessage = "مقادیر زمان‌بندی کلیپ معتبر نیستند."
            return
        }

        let start = Int64((startSeconds * Project.sampleRate).rounded())
        let sourceOffset = Int64((sourceOffsetSeconds * Project.sampleRate).rounded())
        let length = Int64((lengthSeconds * Project.sampleRate).rounded())
        guard length > 0,
              sourceOffset <= asset.frames,
              length <= asset.frames - sourceOffset,
              start <= Int64.max - length else {
            errorMessage = "محدوده برش از طول فایل صوتی بیشتر است."
            return
        }

        current.tracks[trackIndex].clips[clipIndex].startFrame = start
        current.tracks[trackIndex].clips[clipIndex].sourceOffsetFrame = sourceOffset
        current.tracks[trackIndex].clips[clipIndex].lengthFrames = length
        mutate(structural: true) { $0 = current }
        errorMessage = nil
    }

    /// Splits a clip at the current timeline position without changing its audio.
    func splitClip(trackID: UUID, clipID: UUID, atSeconds seconds: Double) {
        guard !engine.isRecording,
              !engine.isStartingRecording,
              !engine.isFinalizingRecording,
              !engine.isPlaying else {
            errorMessage = "برای تقسیم کلیپ، پخش و ضبط را متوقف کن."
            return
        }
        guard var current = project,
              let trackIndex = current.tracks.firstIndex(where: { $0.id == trackID }),
              let clipIndex = current.tracks[trackIndex].clips.firstIndex(where: { $0.id == clipID }),
              seconds.isFinite,
              seconds >= 0,
              seconds <= Double(Int64.max) / Project.sampleRate else {
            errorMessage = "موقعیت تقسیم معتبر نیست."
            return
        }

        let splitFrame = Int64((seconds * Project.sampleRate).rounded())
        let original = current.tracks[trackIndex].clips[clipIndex]
        let clipEnd = original.startFrame + original.lengthFrames

        guard splitFrame > original.startFrame,
              splitFrame < clipEnd else {
            errorMessage = "نشانگر پخش باید داخل محدوده کلیپ باشد."
            return
        }

        let leftLength = splitFrame - original.startFrame
        let rightSourceOffset = original.sourceOffsetFrame + leftLength
        let rightLength = original.lengthFrames - leftLength

        current.tracks[trackIndex].clips[clipIndex].lengthFrames = leftLength
        current.tracks[trackIndex].clips.insert(
            Clip(
                assetID: original.assetID,
                startFrame: splitFrame,
                sourceOffsetFrame: rightSourceOffset,
                lengthFrames: rightLength
            ),
            at: clipIndex + 1
        )

        mutate(structural: true) { $0 = current }
        errorMessage = nil
    }

    /// Duplicates a clip immediately after its current timeline position.
    func duplicateClip(trackID: UUID, clipID: UUID) {
        guard !engine.isRecording,
              !engine.isStartingRecording,
              !engine.isFinalizingRecording,
              !engine.isPlaying else {
            errorMessage = "برای تکثیر کلیپ، پخش و ضبط را متوقف کن."
            return
        }
        guard var current = project,
              let trackIndex = current.tracks.firstIndex(where: { $0.id == trackID }),
              let clipIndex = current.tracks[trackIndex].clips.firstIndex(where: { $0.id == clipID }) else {
            errorMessage = "کلیپ موردنظر پیدا نشد."
            return
        }

        let original = current.tracks[trackIndex].clips[clipIndex]
        guard original.startFrame >= 0,
              original.lengthFrames > 0,
              original.startFrame <= Int64.max - original.lengthFrames else {
            errorMessage = "محدوده کلیپ برای تکثیر معتبر نیست."
            return
        }

        var duplicate = original
        duplicate.id = UUID()
        duplicate.startFrame = original.startFrame + original.lengthFrames
        current.tracks[trackIndex].clips.insert(duplicate, at: clipIndex + 1)

        mutate(structural: true) { $0 = current }
        errorMessage = nil
    }

    /// Deletes only the selected clip; its source audio asset remains available.
    func deleteClip(trackID: UUID, clipID: UUID) {
        guard !engine.isRecording,
              !engine.isStartingRecording,
              !engine.isFinalizingRecording,
              !engine.isPlaying else {
            errorMessage = "برای حذف کلیپ، پخش و ضبط را متوقف کن."
            return
        }
        guard var current = project,
              let trackIndex = current.tracks.firstIndex(where: { $0.id == trackID }),
              let clipIndex = current.tracks[trackIndex].clips.firstIndex(where: { $0.id == clipID }) else {
            errorMessage = "کلیپ موردنظر پیدا نشد."
            return
        }

        current.tracks[trackIndex].clips.remove(at: clipIndex)
        current.removeUnusedAssets()
        mutate(structural: true) { $0 = current }
        errorMessage = nil
    }

    /// Removes the track from the project. Its audio files stay on disk.
    func deleteTrack(_ id: UUID) {
        guard !engine.isRecording,
              !engine.isStartingRecording,
              !engine.isFinalizingRecording else {
            errorMessage = "تا وقتی ضبط یا ذخیره‌سازی ضبط در جریانه نمی‌شه تراک حذف کرد."
            return
        }

        mutate(structural: true) {
            $0.tracks.removeAll { $0.id == id }
            $0.removeUnusedAssets()
        }
    }

    func audioURL(for track: Track) -> URL? {
        guard let p = project,
              let clip = track.clips.first,
              let asset = p.asset(clip.assetID) else {
            return nil
        }

        return store.audioFolder(for: p.id)
            .appendingPathComponent(asset.fileName)
    }

    func exportMixdown() {
        guard let snapshot = project else {
            errorMessage = "اول یک پروژه باز کن."
            return
        }
        guard !isExportingMixdown,
              !engine.isRecording,
              !engine.isStartingRecording,
              !engine.isFinalizingRecording else {
            errorMessage = "برای خروجی گرفتن، اول ضبط را تمام کن."
            return
        }

        invalidateMixdown()
        let exportGeneration = mixdownGeneration
        isExportingMixdown = true
        errorMessage = nil

        let folder = store.audioFolder(for: snapshot.id)
        let fileName = "Mixdown-\(UUID().uuidString).wav"
        let destination = store.folder(for: snapshot.id)
            .appendingPathComponent(fileName)

        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    try ProjectMixdownExporter.export(
                        project: snapshot,
                        audioFolder: folder,
                        destination: destination
                    )
                }.value

                guard project?.id == snapshot.id,
                      mixdownGeneration == exportGeneration else {
                    try? FileManager.default.removeItem(at: destination)
                    isExportingMixdown = false
                    return
                }
                mixdownURL = destination
            } catch {
                if project?.id == snapshot.id,
                   mixdownGeneration == exportGeneration {
                    errorMessage = "خروجی میکس ناموفق بود: \(error.localizedDescription)"
                }
            }
            isExportingMixdown = false
        }
    }

    // MARK: Internals

    private func add(take: RecordedTake) {
        guard var updated = project else { return }

        let count = updated.tracks.filter {
            $0.kind == .recording
        }.count + 1

        updated.assets.append(take.asset)
        updated.tracks.append(
            Track(
                name: "Take \(count)",
                kind: .recording,
                colorHex: Self.takeColors[
                    (count - 1) % Self.takeColors.count
                ],
                clips: [take.clip]
            )
        )

        // Persist the finished recording before touching the live audio graph.
        // Cancel any older debounced snapshot so it cannot overwrite this Take.
        saveTask?.cancel()
        saveTask = nil
        invalidateMixdown()
        project = updated

        var messages: [String] = []
        do {
            try store.save(updated)
        } catch {
            messages.append("ذخیرهٔ فوری Take ناموفق بود: \(error.localizedDescription)")
            scheduleSave()
        }

        do {
            try engine.load(
                project: updated,
                audioFolder: store.audioFolder(for: updated.id)
            )
        } catch {
            messages.append("Take ذخیره شد، اما آماده‌سازی پخش ناموفق بود: \(error.localizedDescription)")
        }

        loadPeaks()
        errorMessage = messages.isEmpty ? nil : messages.joined(separator: " ")
    }

    private func updateTrack(
        _ id: UUID,
        _ change: (inout Track) -> Void
    ) {
        mutate { p in
            if let i = p.tracks.firstIndex(
                where: { $0.id == id }
            ) {
                change(&p.tracks[i])
            }
        }
    }

    private func mutate(
        structural: Bool = false,
        saveNow: Bool = false,
        _ change: (inout Project) -> Void
    ) {
        guard var p = project else { return }

        change(&p)

        if structural {
            do {
                try engine.load(
                    project: p,
                    audioFolder: store.audioFolder(for: p.id)
                )
            } catch {
                errorMessage = error.localizedDescription
                return
            }
        } else {
            engine.apply(p)
        }

        invalidateMixdown()
        project = p

        if saveNow {
            saveTask?.cancel()
            saveTask = nil
            do {
                try store.save(p)
            } catch {
                errorMessage = "ذخیره پروژه ناموفق بود: \(error.localizedDescription). فایل صوتی روی گوشی هست."
                scheduleSave()
            }
        } else {
            scheduleSave()
        }
    }

    // MARK: Persistence

    private func flushPendingSave() throws {
        saveTask?.cancel()
        saveTask = nil

        guard let current = project else { return }

        do {
            // Save even when no debounce task is pending: the last automatic
            // save may have failed and already cleared its task reference.
            try store.save(current)
        } catch {
            errorMessage = "ذخیره پروژه پیش از جابه‌جایی ناموفق بود: \(error.localizedDescription)"
            scheduleSave()
            throw error
        }
    }

    /// Synchronously persists the current project when the app is leaving foreground.
    func saveImmediately() {
        saveTask?.cancel()
        saveTask = nil

        guard let current = project else { return }

        do {
            try store.save(current)
        } catch {
            errorMessage = "ذخیره پروژه ناموفق بود: \(error.localizedDescription)"
            scheduleSave()
        }
    }

    // MARK: Mixdown invalidation

    private func invalidateMixdown() {
        mixdownGeneration &+= 1
        if let mixdownURL {
            try? FileManager.default.removeItem(at: mixdownURL)
        }
        mixdownURL = nil
    }

    // MARK: Autosave

    private func scheduleSave() {
        guard let snapshot = project else { return }

        saveTask?.cancel()
        saveTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: 600_000_000)
            } catch {
                return
            }

            guard !Task.isCancelled,
                  let self else {
                return
            }

            do {
                // Capture the exact project version that triggered this save.
                // A later project switch must not redirect this write to a
                // different project or discard the previous project's edits.
                try self.store.save(snapshot)
            } catch {
                if self.project?.id == snapshot.id {
                    self.errorMessage = "ذخیره خودکار پروژه ناموفق بود: \(error.localizedDescription)"
                }
            }

            self.saveTask = nil
        }
    }

    // MARK: Waveforms

    private func loadPeaks() {
        guard let p = project else { return }

        let projectID = p.id
        let folder = store.audioFolder(for: projectID)

        for asset in p.assets where peaks[asset.id] == nil {
            let url = folder.appendingPathComponent(
                asset.fileName
            )
            let id = asset.id

            Task.detached(priority: .utility) { [weak self] in
                do {
                    let result = try WaveformPeaks.compute(url: url)
                    await self?.setPeaks(id, result, projectID: projectID)
                } catch {
                    await self?.setWaveformError(
                        error.localizedDescription,
                        projectID: projectID
                    )
                }
            }
        }
    }

    private func setPeaks(
        _ id: UUID,
        _ values: [Float],
        projectID: UUID
    ) {
        guard project?.id == projectID,
              project?.assets.contains(where: { $0.id == id }) == true else {
            return
        }
        peaks[id] = values
    }

    private func setWaveformError(_ message: String, projectID: UUID) {
        guard project?.id == projectID else { return }
        errorMessage = "محاسبه شکل موج ناموفق بود: \(message)"
    }
}
