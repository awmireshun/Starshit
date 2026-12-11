
import SwiftUI
import Foundation
import UniformTypeIdentifiers

struct StudioView: View {
    @ObservedObject var studio: StudioViewModel
    @ObservedObject var engine: MultitrackEngine

    @State private var renameID: UUID?
    @State private var renameText = ""
    @State private var scrub = 0.0
    @State private var scrubbing = false
    @State private var showAddAudioPicker = false
    @State private var editingClip: ClipEditorTarget?

    var body: some View {
        if let project = studio.project {
            VStack(spacing: 14) {
                Text(project.name)
                    .font(.headline)
                    .lineLimit(1)

                Button {
                    showAddAudioPicker = true
                } label: {
                    Label("افزودن ترک صوتی", systemImage: "plus")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(
                    engine.isRecording ||
                    engine.isStartingRecording ||
                    engine.isFinalizingRecording
                )

                if studio.isExportingMixdown {
                    HStack {
                        ProgressView()
                        Text("در حال ساخت فایل میکس...")
                            .font(.footnote)
                    }
                    .frame(maxWidth: .infinity)
                } else {
                    Button {
                        studio.exportMixdown()
                    } label: {
                        Label("خروجی میکس کامل", systemImage: "waveform")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(
                        engine.isRecording ||
                        engine.isStartingRecording ||
                        engine.isFinalizingRecording ||
                        project.tracks.isEmpty
                    )
                }

                if let mixdownURL = studio.mixdownURL {
                    ShareLink(item: mixdownURL) {
                        Label("اشتراک‌گذاری فایل میکس نهایی", systemImage: "square.and.arrow.up")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }

                transportCard(project)

                if engine.isRecording {
                    recordingCard
                }

                if let error = studio.errorMessage {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }

                ForEach(project.tracks) { track in
                    TrackRowView(
                        track: track,
                        project: project,
                        peaks: studio.peaks,
                        position: engine.position,
                        shareURL: studio.audioURL(for: track),
                        onVolume: { studio.setVolume(track.id, $0) },
                        onPan: { studio.setPan(track.id, $0) },
                        onMute: { studio.toggleMute(track.id) },
                        onSolo: { studio.toggleSolo(track.id) },
                        onRename: {
                            renameText = track.name
                            renameID = track.id
                        },
                        onDelete: {
                            studio.deleteTrack(track.id)
                        },
                        onEditClip: { clip in
                            editingClip = ClipEditorTarget(trackID: track.id, clip: clip)
                        },
                        onSplitClip: { clip in
                            studio.splitClip(
                                trackID: track.id,
                                clipID: clip.id,
                                atSeconds: engine.position
                            )
                        },
                        onDuplicateClip: { clip in
                            studio.duplicateClip(trackID: track.id, clipID: clip.id)
                        },
                        onDeleteClip: { clip in
                            studio.deleteClip(trackID: track.id, clipID: clip.id)
                        },
                        onMoveClip: { clip, startSeconds in
                            studio.updateClip(
                                trackID: track.id,
                                clipID: clip.id,
                                startSeconds: startSeconds,
                                sourceOffsetSeconds: Double(clip.sourceOffsetFrame) / Project.sampleRate,
                                lengthSeconds: Double(clip.lengthFrames) / Project.sampleRate
                            )
                        },
                        onUpdateClip: { clip, start, sourceOffset, length in
                            studio.updateClip(
                                trackID: track.id,
                                clipID: clip.id,
                                startSeconds: start,
                                sourceOffsetSeconds: sourceOffset,
                                lengthSeconds: length
                            )
                        }
                    )
                }

                masterCard(project)
            }
            .sheet(item: $editingClip) { target in
                ClipEditorSheet(clip: target.clip) { start, sourceOffset, length in
                    studio.updateClip(
                        trackID: target.trackID,
                        clipID: target.clip.id,
                        startSeconds: start,
                        sourceOffsetSeconds: sourceOffset,
                        lengthSeconds: length
                    )
                }
            }
            .fileImporter(
                isPresented: $showAddAudioPicker,
                allowedContentTypes: [.audio],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    if let url = urls.first {
                        studio.addAudioTrack(from: url)
                    }
                case .failure(let error):
                    studio.errorMessage = error.localizedDescription
                }
            }
            .onAppear {
                scrub = engine.position
            }
            .onChange(of: project.id) { _ in
                scrubbing = false
                scrub = engine.position
            }
            .onChange(of: engine.position) { newPosition in
                if !scrubbing {
                    scrub = max(0, newPosition)
                }
            }
            .onChange(of: engine.durationSeconds) { duration in
                scrub = min(max(scrub, 0), max(duration, 1))
            }
            .alert(
                "تغییر نام تراک",
                isPresented: Binding(
                    get: { renameID != nil },
                    set: {
                        if !$0 {
                            renameID = nil
                        }
                    }
                )
            ) {
                TextField("نام", text: $renameText)

                Button("ذخیره") {
                    if let id = renameID {
                        studio.rename(id, to: renameText)
                    }
                    renameID = nil
                }

                Button("لغو", role: .cancel) {
                    renameID = nil
                }
            }
        }
    }

    // MARK: - Transport

    private func transportCard(_ project: Project) -> some View {
        let duration = max(
            0,
            engine.durationSeconds.isFinite
                ? engine.durationSeconds
                : 0
        )

        return VStack(spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text(timeString(engine.position))
                    .font(.title2.monospacedDigit().weight(.semibold))

                Text("/ " + timeString(duration))
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.secondary)

                Spacer()
            }

            Slider(
                value: $scrub,
                in: 0...max(duration, 1)
            ) { editing in
                scrubbing = editing

                if !editing {
                    engine.seek(to: scrub)
                }
            }
            .disabled(engine.isRecording)

            HStack(spacing: 18) {
                Button {
                    scrub = 0
                    engine.seek(to: 0)
                } label: {
                    Image(systemName: "backward.end.fill")
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(.bordered)
                .disabled(engine.isRecording)

                Button {
                    studio.togglePlay()
                } label: {
                    Image(
                        systemName:
                            engine.isPlaying && !engine.isRecording
                            ? "pause.fill"
                            : "play.fill"
                    )
                    .font(.title3)
                    .frame(width: 44, height: 44)
                }
                .buttonStyle(.borderedProminent)
                .disabled(engine.isRecording)

                Button {
                    studio.toggleRecord()
                } label: {
                    Image(
                        systemName:
                            engine.isFinalizingRecording
                            ? "hourglass"
                            : (engine.isRecording ? "stop.fill" : "circle.fill")
                    )
                    .font(.title3)
                    .frame(width: 44, height: 44)
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accentBright)
                .disabled(
                    engine.isStartingRecording ||
                    engine.isFinalizingRecording
                )
            }

            HStack {
                Toggle(
                    "مترونوم",
                    isOn: $engine.metronomeEnabled
                )

                Toggle(
                    "کانت‌این",
                    isOn: $engine.countInEnabled
                )
            }
            .toggleStyle(.switch)
            .font(.subheadline)
            .disabled(engine.isRecording)

            Stepper(
                "BPM: \(Int(project.bpm))",
                value: Binding(
                    get: { project.bpm },
                    set: { studio.setBPM($0) }
                ),
                in: 40...240,
                step: 1
            )
            .font(.subheadline)
            .disabled(engine.isRecording)

            VStack(alignment: .leading, spacing: 4) {
                Text(
                    "اصلاح دستی هم‌زمانی: " +
                    "\(Int(project.latencyOffsetMs)) ms  · " +
                    "تخمین مسیر صدا: " +
                    "\(Int(engine.estimatedLatencyMs)) ms (فقط اطلاعاتی)"
                )
                .font(.caption)

                Slider(
                    value: Binding(
                        get: { project.latencyOffsetMs },
                        set: { studio.setLatencyOffset($0) }
                    ),
                    in: -150...150,
                    step: 1
                )
                .disabled(engine.isRecording)

                Text(
                    "تخمین مسیر صدا به‌صورت خودکار از ضبط کم نمی‌شود؛ " +
                    "برای تنظیم دقیق، با تست Loopback مقدار دستی را کالیبره کن."
                )
                .font(.caption2)
                .foregroundStyle(.secondary)
            }

            Text(
                "برای ضبط حتماً هدفون بزن تا صدای بیت وارد میکروفون نشه."
            )
            .font(.caption2)
            .foregroundStyle(.secondary)

            if !engine.routeDescription.isEmpty {
                Text(engine.routeDescription)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if let message = engine.message {
                HStack(alignment: .top) {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(Theme.ember)

                    Spacer()

                    Button {
                        engine.message = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
            }
        }
        .padding()
        .studioCard()
    }

    // MARK: - Recording

    private var recordingCard: some View {
        VStack(spacing: 10) {
            HStack {
                Circle()
                    .fill(Theme.accentBright)
                    .frame(width: 10, height: 10)

                Text(
                    engine.countingIn
                    ? "کانت‌این…"
                    : "در حال ضبط  \(timeString(engine.recordingSeconds))"
                )
                .font(.subheadline.weight(.semibold))

                Spacer()
            }

            LiveWaveform(peaks: engine.livePeaks)
                .frame(height: 56)

            ProgressView(
                value: Double(
                    engine.inputLevel.isFinite
                    ? min(max(engine.inputLevel, 0), 1)
                    : 0
                )
            )
            .tint(Theme.ember)
        }
        .padding()
        .studioCard()
    }

    // MARK: - Master

    private func masterCard(_ project: Project) -> some View {
        HStack {
            Image(systemName: "speaker.wave.3.fill")
                .foregroundStyle(Theme.ember)

            Text("Master")
                .font(.subheadline.weight(.semibold))

            Slider(
                value: Binding(
                    get: {
                        Double(project.masterVolume)
                    },
                    set: {
                        studio.setMaster(Float($0))
                    }
                ),
                in: 0...1
            )
        }
        .padding()
        .studioCard()
    }

    // MARK: - Time

    private func timeString(_ seconds: Double) -> String {
        let safe = max(0, seconds.isFinite ? seconds : 0)
        let minutes = Int(safe) / 60
        let remaining = safe - Double(minutes * 60)

        return String(
            format: "%d:%04.1f",
            minutes,
            remaining
        )
    }
}

// MARK: - Track Row

struct TrackRowView: View {
    let track: Track
    let project: Project
    let peaks: [UUID: [Float]]
    let position: Double
    let shareURL: URL?

    let onVolume: (Float) -> Void
    let onPan: (Float) -> Void
    let onMute: () -> Void
    let onSolo: () -> Void
    let onRename: () -> Void
    let onDelete: () -> Void
    let onEditClip: (Clip) -> Void
    let onSplitClip: (Clip) -> Void
    let onDuplicateClip: (Clip) -> Void
    let onDeleteClip: (Clip) -> Void
    let onMoveClip: (Clip, Double) -> Void
    let onUpdateClip: (Clip, Double, Double, Double) -> Void

    private var color: Color {
        Color(hex: track.colorHex)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Circle()
                    .fill(color)
                    .frame(width: 10, height: 10)

                Text(track.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)

                Spacer()

                toggleButton(
                    "Mute",
                    on: track.isMuted,
                    action: onMute
                )

                toggleButton(
                    "Solo",
                    on: track.isSolo,
                    action: onSolo
                )

                Menu {
                    if !track.clips.isEmpty {
                        ForEach(Array(track.clips.enumerated()), id: \.element.id) { index, clip in
                            let clipNumber = index + 1

                            Button(
                                "ویرایش کلیپ \(clipNumber)",
                                systemImage: "scissors"
                            ) {
                                onEditClip(clip)
                            }
                            Button(
                                "تقسیم کلیپ \(clipNumber) در نشانگر پخش",
                                systemImage: "scissors"
                            ) {
                                onSplitClip(clip)
                            }
                            Button(
                                "تکثیر کلیپ \(clipNumber)",
                                systemImage: "plus.square.on.square"
                            ) {
                                onDuplicateClip(clip)
                            }
                            Button(
                                "حذف کلیپ \(clipNumber)",
                                systemImage: "trash",
                                role: .destructive
                            ) {
                                onDeleteClip(clip)
                            }
                        }
                    }

                    Button(
                        "تغییر نام",
                        systemImage: "pencil",
                        action: onRename
                    )

                    if let url = shareURL {
                        ShareLink(item: url) {
                            Label(
                                "اشتراک‌گذاری فایل منبع کلیپ اول",
                                systemImage: "square.and.arrow.up"
                            )
                        }
                    }

                    Button(
                        "حذف تراک",
                        systemImage: "trash",
                        role: .destructive,
                        action: onDelete
                    )
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.title3)
                }
            }

            WaveformLane(
                track: track,
                project: project,
                peaks: peaks,
                position: position,
                color: color,
                onMoveClip: onMoveClip,
                onUpdateClip: onUpdateClip
            )
            .frame(height: 48)

            HStack(spacing: 8) {
                Image(systemName: "speaker.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Slider(
                    value: Binding(
                        get: { Double(track.volume) },
                        set: { onVolume(Float($0)) }
                    ),
                    in: 0...1
                )
            }

            HStack(spacing: 8) {
                Text("L")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Slider(
                    value: Binding(
                        get: { Double(track.pan) },
                        set: { onPan(Float($0)) }
                    ),
                    in: -1...1
                )

                Text("R")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
        .studioCard()
    }

    private func toggleButton(
        _ label: String,
        on: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(label, action: action)
            .buttonStyle(.bordered)
            .tint(on ? Theme.accent : .gray)
            .controlSize(.small)
    }
}

private struct ClipEditorTarget: Identifiable {
    let trackID: UUID
    let clip: Clip
    var id: UUID { clip.id }
}

private struct ClipEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var startText: String
    @State private var sourceOffsetText: String
    @State private var lengthText: String
    let onSave: (Double, Double, Double) -> Void

    init(clip: Clip, onSave: @escaping (Double, Double, Double) -> Void) {
        _startText = State(initialValue: Self.secondsString(Double(clip.startFrame) / Project.sampleRate))
        _sourceOffsetText = State(initialValue: Self.secondsString(Double(clip.sourceOffsetFrame) / Project.sampleRate))
        _lengthText = State(initialValue: Self.secondsString(Double(clip.lengthFrames) / Project.sampleRate))
        self.onSave = onSave
    }

    private static func secondsString(_ value: Double) -> String {
        let formatter = NumberFormatter()
        formatter.locale = .current
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = false
        formatter.minimumFractionDigits = 3
        formatter.maximumFractionDigits = 3
        return formatter.string(from: NSNumber(value: value))
            ?? String(format: "%.3f", value)
    }

    private func parseSeconds(_ text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let formatter = NumberFormatter()
        formatter.locale = .current
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = false
        formatter.isLenient = false

        var candidate = trimmed
        let separator = formatter.decimalSeparator ?? "."
        if separator != ".", candidate.contains("."), !candidate.contains(separator) {
            candidate = candidate.replacingOccurrences(of: ".", with: separator)
        } else if separator == ".", candidate.contains(","), !candidate.contains(".") {
            candidate = candidate.replacingOccurrences(of: ",", with: ".")
        }

        return formatter.number(from: candidate)?.doubleValue
            ?? Double(candidate)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("زمان‌بندی (ثانیه)") {
                    TextField("شروع روی تایم‌لاین", text: $startText)
                        .keyboardType(.decimalPad)
                    TextField("برش از ابتدای فایل", text: $sourceOffsetText)
                        .keyboardType(.decimalPad)
                    TextField("مدت کلیپ", text: $lengthText)
                        .keyboardType(.decimalPad)
                }
                Section {
                    Text("شروع، محل قرارگیری کلیپ روی تایم‌لاین است. برش ابتدا و مدت، بخش شنیده‌شده از فایل اصلی را تعیین می‌کنند.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("ویرایش کلیپ")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("لغو") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("ذخیره") {
                        guard let start = parseSeconds(startText),
                              let source = parseSeconds(sourceOffsetText),
                              let length = parseSeconds(lengthText),
                              start.isFinite, source.isFinite, length.isFinite,
                              start >= 0, source >= 0, length > 0 else { return }
                        onSave(start, source, length)
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.medium])
    }
}

// MARK: - Waveform Lane

struct WaveformLane: View {
    let track: Track
    let project: Project
    let peaks: [UUID: [Float]]
    let position: Double
    let color: Color
    let onMoveClip: (Clip, Double) -> Void
    let onUpdateClip: (Clip, Double, Double, Double) -> Void

    var body: some View {
        Canvas { context, size in
            let sampleRate = Project.sampleRate

            guard size.width > 0,
                  size.height > 0,
                  sampleRate > 0 else {
                return
            }

            let totalFrames = max(
                project.durationFrames,
                1
            )

            let totalSeconds =
                Double(totalFrames) / sampleRate

            let binFrames = max(
                Double(WaveformPeaks.binFrames),
                1
            )

            for clip in track.clips {
                guard let values = peaks[clip.assetID],
                      !values.isEmpty,
                      clip.lengthFrames > 0 else {
                    continue
                }

                let clipStart =
                    Double(clip.startFrame) / sampleRate

                let clipDuration =
                    Double(clip.lengthFrames) / sampleRate

                let x0 = CGFloat(
                    clipStart / totalSeconds
                ) * size.width

                let width = CGFloat(
                    clipDuration / totalSeconds
                ) * size.width

                guard width > 0 else {
                    continue
                }

                let rect = CGRect(
                    x: x0,
                    y: 0,
                    width: width,
                    height: size.height
                )

                context.fill(
                    Path(
                        roundedRect: rect,
                        cornerRadius: 6
                    ),
                    with: .color(color.opacity(0.15))
                )

                let sourceOffset = max(
                    0,
                    project.effectiveOffsetFrames(for: clip)
                )

                var x = max(0, x0)
                let endX = min(size.width, x0 + width)

                while x < endX {
                    let relativeX = Double(x - x0)

                    let relativeTime =
                        relativeX / Double(width) * clipDuration

                    let nextRelativeTime =
                        (relativeX + 2) / Double(width) * clipDuration

                    let sourceFrame0 =
                        Double(sourceOffset) +
                        relativeTime * sampleRate

                    let sourceFrame1 =
                        Double(sourceOffset) +
                        nextRelativeTime * sampleRate

                    let rawB0 = Int(
                        max(0, sourceFrame0 / binFrames)
                    )

                    let rawB1 = Int(
                        max(
                            Double(rawB0 + 1),
                            ceil(sourceFrame1 / binFrames)
                        )
                    )

                    let b0 = min(
                        max(rawB0, 0),
                        values.count
                    )

                    let b1 = min(
                        max(rawB1, b0),
                        values.count
                    )

                    var peak: Float = 0

                    if b0 < b1 {
                        for index in b0..<b1 {
                            let value = values[index]

                            if value.isFinite {
                                peak = max(
                                    peak,
                                    abs(value)
                                )
                            }
                        }
                    }

                    let safePeak = min(max(peak, 0), 1)

                    let height = max(
                        1,
                        CGFloat(safePeak) * size.height
                    )

                    context.fill(
                        Path(
                            CGRect(
                                x: x,
                                y: (size.height - height) / 2,
                                width: 1.5,
                                height: height
                            )
                        ),
                        with: .color(color)
                    )

                    x += 2
                }
            }

            let safePosition = max(
                0,
                position.isFinite ? position : 0
            )

            let playheadX = CGFloat(
                min(safePosition / totalSeconds, 1)
            ) * size.width

            context.fill(
                Path(
                    CGRect(
                        x: playheadX,
                        y: 0,
                        width: 1.5,
                        height: size.height
                    )
                ),
                with: .color(.white)
            )
        }
        .overlay {
            GeometryReader { proxy in
                let laneWidth = proxy.size.width
                let laneHeight = proxy.size.height
                let totalFrames = max(project.durationFrames, 1)

                ZStack(alignment: .topLeading) {
                    ForEach(track.clips) { clip in
                        let clipStart = CGFloat(Double(clip.startFrame) / Double(totalFrames)) * laneWidth
                        let clipWidth = CGFloat(Double(clip.lengthFrames) / Double(totalFrames)) * laneWidth
                        let clipEnd = clipStart + clipWidth
                        let visibleStart = max(clipStart, 0)
                        let visibleEnd = min(clipEnd, laneWidth)
                        let visibleWidth = max(0, visibleEnd - visibleStart)

                        if laneWidth > 0,
                           clipWidth > 0,
                           clipEnd > 0,
                           clipStart < laneWidth {
                            // Drag the body to move this clip on the timeline.
                            Rectangle()
                                .fill(Color.clear)
                                .contentShape(Rectangle())
                                .frame(
                                    width: max(0, visibleWidth - 16),
                                    height: laneHeight
                                )
                                .position(
                                    x: (visibleStart + visibleEnd) / 2,
                                    y: laneHeight / 2
                                )
                                .gesture(
                                    DragGesture(minimumDistance: 8)
                                        .onEnded { value in
                                            let deltaFrames =
                                                Double(value.translation.width / laneWidth) * Double(totalFrames)
                                            let newStart = max(
                                                0,
                                                Double(clip.startFrame) + deltaFrames
                                            )
                                            onMoveClip(
                                                clip,
                                                newStart / Project.sampleRate
                                            )
                                        }
                                )

                            // Left handle trims the beginning while preserving source/timeline alignment.
                            Capsule()
                                .fill(Color.white)
                                .overlay(Capsule().stroke(color, lineWidth: 2))
                                .frame(width: 8, height: max(20, laneHeight - 8))
                                .position(x: clipStart + 4, y: laneHeight / 2)
                                .contentShape(Rectangle().inset(by: -8))
                                .gesture(
                                    DragGesture(minimumDistance: 2)
                                        .onEnded { value in
                                            let requested = Int64(
                                                (Double(value.translation.width / laneWidth) * Double(totalFrames)).rounded()
                                            )
                                            let minimumDelta = max(-clip.sourceOffsetFrame, -clip.startFrame)
                                            let maximumDelta = max(0, clip.lengthFrames - 1)
                                            let delta = min(max(requested, minimumDelta), maximumDelta)
                                            let newStart = max(0, clip.startFrame + delta)
                                            let newOffset = max(0, clip.sourceOffsetFrame + delta)
                                            let newLength = clip.lengthFrames - delta

                                            onUpdateClip(
                                                clip,
                                                Double(newStart) / Project.sampleRate,
                                                Double(newOffset) / Project.sampleRate,
                                                Double(newLength) / Project.sampleRate
                                            )
                                        }
                                )

                            // Right handle trims or extends the end within the source file.
                            Capsule()
                                .fill(Color.white)
                                .overlay(Capsule().stroke(color, lineWidth: 2))
                                .frame(width: 8, height: max(20, laneHeight - 8))
                                .position(x: clipEnd - 4, y: laneHeight / 2)
                                .contentShape(Rectangle().inset(by: -8))
                                .gesture(
                                    DragGesture(minimumDistance: 2)
                                        .onEnded { value in
                                            guard let asset = project.asset(clip.assetID) else {
                                                return
                                            }
                                            let requested = Int64(
                                                (Double(value.translation.width / laneWidth) * Double(totalFrames)).rounded()
                                            )
                                            let maximumLength = max(
                                                1,
                                                asset.frames - clip.sourceOffsetFrame
                                            )
                                            let newLength = min(
                                                max(1, clip.lengthFrames + requested),
                                                maximumLength
                                            )
                                            onUpdateClip(
                                                clip,
                                                Double(clip.startFrame) / Project.sampleRate,
                                                Double(clip.sourceOffsetFrame) / Project.sampleRate,
                                                Double(newLength) / Project.sampleRate
                                            )
                                        }
                                )
                        }
                    }
                }
            }
        }
        .clipped()
    }
}

// MARK: - Live Waveform

struct LiveWaveform: View {
    let peaks: [Float]

    var body: some View {
        Canvas { context, size in
            guard size.width > 0,
                  size.height > 0 else {
                return
            }

            let barWidth: CGFloat = 3

            let slots = max(
                1,
                Int(size.width / barWidth)
            )

            let visible = peaks.suffix(slots)

            var x = size.width -
                CGFloat(visible.count) * barWidth

            for value in visible {
                let safeValue: Float =
                    value.isFinite
                    ? min(max(value, 0), 1)
                    : 0

                let height = max(
                    2,
                    CGFloat(safeValue) * size.height
                )

                context.fill(
                    Path(
                        CGRect(
                            x: x,
                            y: (size.height - height) / 2,
                            width: barWidth - 1,
                            height: height
                        )
                    ),
                    with: .color(Theme.ember)
                )

                x += barWidth
            }
        }
        .clipped()
    }
}
