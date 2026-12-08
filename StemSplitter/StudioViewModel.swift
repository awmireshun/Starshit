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

private func setPeaks(errorMessage = "تا وقتی ضبط در جریانه نمی‌شه تراک حذف کرد."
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

private func setPeaks(_ id: UUID,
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
