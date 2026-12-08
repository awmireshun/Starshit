
import SwiftUI
import Foundation

@MainActor
final class StudioViewModel: ObservableObject {

    @Published private(set) var project: Project?
    @Published private(set) var peaks: [UUID: [Float]] = [:]
    @Published var errorMessage: String?

    let engine = MultitrackEngine()

    private let store = ProjectStore.shared

    private var saveTask: Task<Void, Never>?
    private var waveformGeneration = UUID()

    private static let stemColors: [Stem: UInt32] = [
        .vocals: 0xF66C3F,
        .drums: 0xE42721,
        .bass: 0xB3261E,
        .other: 0xFF9A3C
    ]

    private static let takeColors: [UInt32] = [
        0xFFFCFD,
        0xFFB36B,
        0xFF7A7A,
        0xFFD9A0
    ]

    init() {
        engine.onTakeFinished = { [weak self] take in
            self?.add(take: take)
        }
    }

    // MARK: - Project

    func createProject(
        name: String,
        stemURLs: [Stem: URL]
    ) throws {

        var project = try store.createProject(
            name: name.isEmpty ? "Untitled" : name
        )

        do {

            for stem in Stem.allCases {

                guard let url = stemURLs[stem] else {
                    continue
                }

                let asset = try store.importAudio(
                    from: url,
                    projectID: project.id
                )

                project.assets.append(asset)

                let clip = Clip(
                    assetID: asset.id,
                    startFrame: 0,
                    lengthFrames: asset.frames
                )

                let track = Track(
                    name: stem.title,
                    kind: .stem,
                    colorHex: Self.stemColors[stem] ?? 0xE42721,
                    clips: [clip]
                )

                project.tracks.append(track)
            }

            try store.save(project)

            try open(project)

        } catch {

            try? store.deleteProjectFiles(project.id)

            throw error
        }
    }

    func open(_ newProject: Project) throws {

        try engine.load(
            project: newProject,
            audioFolder: store.audioFolder(for: newProject.id)
        )

        project = newProject

        waveformGeneration = UUID()
        peaks = [:]

        loadPeaks()
    }

    func stopEverything() async {

        if engine.isRecording,
           let take = await engine.stopRecording() {
            add(take: take)
        }

        while engine.isFinalizingRecording {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }

        engine.stop()
    }

    // MARK: - Transport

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

        guard !engine.isStartingRecording,
              !engine.isFinalizingRecording else {
            return
        }

        Task { @MainActor in

            do {

                if engine.isRecording {

                    if let take = await engine.stopRecording() {
                        add(take: take)
                    }

                } else {

                    try await engine.startRecording()
                }

            } catch {

                errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: - Mixer

    func setVolume(_ id: UUID, _ value: Float) {
        updateTrack(id) {
            $0.volume = value
        }
    }

    func setPan(_ id: UUID, _ value: Float) {
        updateTrack(id) {
            $0.pan = value
        }
    }

    func toggleMute(_ id: UUID) {
        updateTrack(id) {
            $0.isMuted.toggle()
        }
    }

    func toggleSolo(_ id: UUID) {
        updateTrack(id) {
            $0.isSolo.toggle()
        }
    }

    func rename(_ id: UUID, to name: String) {

        let trimmed = name.trimmingCharacters(
            in: .whitespacesAndNewlines
        )

        guard !trimmed.isEmpty else {
            return
        }

        updateTrack(id) {
            $0.name = trimmed
        }
    }

    func setMaster(_ value: Float) {
        mutate {
            $0.masterVolume = value
        }
    }

    func setBPM(_ value: Double) {
        mutate {
            $0.bpm = value
        }
    }

    func setLatencyOffset(_ ms: Double) {
        mutate {
            $0.latencyOffsetMs = ms
        }
    }

    func deleteTrack(_ id: UUID) {

        guard !engine.isRecording,
              !engine.isStartingRecording,
              !engine.isFinalizingRecording else {

            errorMessage = "تا وقتی ضبط در جریانه نمی‌شه تراک حذف کرد."
            return
        }

        mutate(structural: true) {
            $0.tracks.removeAll {
                $0.id == id
            }
        }
    }

    func audioURL(for track: Track) -> URL? {

        guard let project,
              let clip = track.clips.first,
              let asset = project.asset(clip.assetID) else {
            return nil
        }

        return store.audioFolder(for: project.id)
            .appendingPathComponent(asset.fileName)
    }

    // MARK: - Takes

    private func add(take: RecordedTake) {

        guard var candidate = project else {
            return
        }

        let count = candidate.tracks.filter {
            $0.kind == .recording
        }.count + 1

        candidate.assets.append(take.asset)

        candidate.tracks.append(
            Track(
                name: "Take \(count)",
                kind: .recording,
                colorHex: Self.takeColors[
                    (count - 1) % Self.takeColors.count
                ],
                clips: [take.clip]
            )
        )

        do {

            try store.save(candidate)

            try engine.load(
                project: candidate,
                audioFolder: store.audioFolder(for: candidate.id)
            )

            project = candidate

            waveformGeneration = UUID()
            peaks = [:]

            loadPeaks()

        } catch {

            project = candidate

            errorMessage = "Take ضبط‌شده ساخته شد، اما به‌روزرسانی پروژه ناموفق بود: \(error.localizedDescription)"

            scheduleSave()
        }
    }

    // MARK: - Updates

    private func updateTrack(
        _ id: UUID,
        _ change: (inout Track) -> Void
    ) {

        mutate { project in

            if let index = project.tracks.firstIndex(
                where: { $0.id == id }
            ) {
                change(&project.tracks[index])
            }
        }
    }

    private func mutate(
        structural: Bool = false,
        saveNow: Bool = false,
        _ change: (inout Project) -> Void
    ) {

        guard var candidate = project else {
            return
        }

        change(&candidate)

        if structural {

            do {

                try engine.load(
                    project: candidate,
                    audioFolder: store.audioFolder(for: candidate.id)
                )

            } catch {

                errorMessage = "تغییر پروژه اعمال نشد: \(error.localizedDescription)"
                return
            }

        } else {

            engine.apply(candidate)
        }

        project = candidate

        if saveNow {

            do {
                try store.save(candidate)
            } catch {
                errorMessage = "ذخیره پروژه ناموفق بود: \(error.localizedDescription). فایل صوتی روی گوشی هست."
            }

        } else {

            scheduleSave()
        }
    }

    // MARK: - Autosave

    private func scheduleSave() {

        saveTask?.cancel()

        saveTask = Task { [weak self] in

            do {
                try await Task.sleep(
                    nanoseconds: 600_000_000
                )
            } catch {
                return
            }

            guard !Task.isCancelled,
                  let self,
                  let project = self.project else {
                return
            }

            do {
                try self.store.save(project)
            } catch {
                self.errorMessage = "ذخیره خودکار ناموفق بود: \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Waveforms

    private func loadPeaks() {

        guard let project else {
            return
        }

        let generation = waveformGeneration
        let folder = store.audioFolder(for: project.id)

        for asset in project.assets {

            let url = folder.appendingPathComponent(
                asset.fileName
            )

            let id = asset.id

            Task.detached(priority: .utility) { [weak self] in

                do {

                    let values = try WaveformPeaks.compute(
                        url: url
                    )

                    await self?.setPeaks(
                        id,
                        values,
                        generation: generation
                    )

                } catch {

                    await self?.setWaveformError(
                        id,
                        error,
                        generation: generation
                    )
                }
            }
        }
    }

    private func setPeaks(
        _ id: UUID,
        _ values: [Float],
        generation: UUID
    ) {

        guard generation == waveformGeneration else {
            return
        }

        peaks[id] = values
    }

    private func setWaveformError(
        _ id: UUID,
        _ error: Error,
        generation: UUID
    ) {

        guard generation == waveformGeneration else {
            return
        }

        errorMessage = "ساخت شکل موج فایل \(id.uuidString.prefix(8)) ناموفق بود: \(error.localizedDescription)"
    }
}
