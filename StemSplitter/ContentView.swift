
import SwiftUI
import UniformTypeIdentifiers
import UIKit

@MainActor
final class AppViewModel: ObservableObject {

    enum Phase {
        case idle
        case working(Double)
        case ready
        case failed(String)
    }

    @Published var phase: Phase = .idle
    @Published var lastProject: Project?
    @Published var savedProjects: [Project] = []

    let studio = StudioViewModel()

    private var songTitle = ""
    private var isSeparating = false
    private var operationGeneration: UInt64 = 0

    init() {
        refreshProjects()
    }

    func refreshProjects() {
        savedProjects = ProjectStore.shared.allProjects()
        lastProject = savedProjects.first
    }

    var isReady: Bool {
        if case .ready = phase { return true }
        return false
    }

    func openLast() {
        guard let project = lastProject else { return }
        openProject(project)
    }

    func openProject(_ project: Project) {
        guard !isSeparating else { return }

        // Opening a project supersedes a pending "new song" transition.
        operationGeneration &+= 1

        do {
            try studio.open(project)
            refreshProjects()
            phase = .ready
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    func newSong() {
        guard !isSeparating else { return }

        operationGeneration &+= 1
        let generation = operationGeneration

        Task { @MainActor in
            await studio.stopEverything()
            guard operationGeneration == generation,
                  !isSeparating else {
                return
            }
            refreshProjects()
            phase = .idle
        }
    }

    func handlePicked(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            phase = .failed(error.localizedDescription)

        case .success(let urls):
            guard let url = urls.first else { return }
            start(url)
        }
    }

    // MARK: - Start

    private func start(_ picked: URL) {
        guard !isSeparating else { return }

        operationGeneration &+= 1
        let generation = operationGeneration
        isSeparating = true
        phase = .working(0)

        let accessed = picked.startAccessingSecurityScopedResource()

        songTitle = picked.deletingPathExtension().lastPathComponent

        Task { @MainActor in
            await studio.stopEverything()
            guard operationGeneration == generation,
                  isSeparating else {
                if accessed {
                    picked.stopAccessingSecurityScopedResource()
                }
                return
            }
            beginSeparation(
                picked,
                accessAlreadyStarted: accessed
            )
        }
    }

    // MARK: - Separation

    private func beginSeparation(
        _ picked: URL,
        accessAlreadyStarted accessed: Bool
    ) {
        phase = .working(0)

        UIApplication.shared.isIdleTimerDisabled = true

        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)

        Task.detached(priority: .userInitiated) { [weak self] in

            defer {
                if accessed {
                    picked.stopAccessingSecurityScopedResource()
                }

                try? FileManager.default.removeItem(at: work)
            }

            do {
                try FileManager.default.createDirectory(
                    at: work,
                    withIntermediateDirectories: true
                )

                let fileExtension = picked.pathExtension.isEmpty
                    ? "audio"
                    : picked.pathExtension

                let local = work.appendingPathComponent(
                    "input.\(fileExtension)"
                )

                try FileManager.default.copyItem(
                    at: picked,
                    to: local
                )

                let separator = Separator()

                let urls = try await separator.separate(
                    inputURL: local,
                    outputDir: work
                ) { progress in

                    Task { @MainActor in
                        self?.updateProgress(progress)
                    }
                }

                try? FileManager.default.removeItem(at: local)

                await self?.finish(urls)

            } catch {
                await self?.fail(error)
            }
        }
    }

    // MARK: - Progress

    private func updateProgress(_ progress: Double) {
        guard isSeparating else { return }

        let safeProgress = min(max(progress, 0), 1)
        phase = .working(safeProgress)
    }

    // MARK: - Finish

    private func finish(_ urls: [Stem: URL]) {
        UIApplication.shared.isIdleTimerDisabled = false

        do {
            try studio.createProject(
                name: songTitle,
                stemURLs: urls
            )

            refreshProjects()
            phase = .ready

        } catch {
            phase = .failed(error.localizedDescription)
        }

        isSeparating = false
    }

    // MARK: - Error

    private func fail(_ error: Error) {
        UIApplication.shared.isIdleTimerDisabled = false

        phase = .failed(error.localizedDescription)
        isSeparating = false
    }
}

// MARK: - Main View

struct ContentView: View {

    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var vm = AppViewModel()
    @State private var showPicker = false
    @State private var showProjects = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {

                    if !vm.isReady {
                        Image(systemName: "waveform")
                            .font(.system(size: 96, weight: .light))
                            .foregroundStyle(Theme.accent)
                            .frame(maxWidth: .infinity)
                            .frame(height: 180)
                    }

                    switch vm.phase {

                    case .idle:
                        pickerCard(
                            message: "یه آهنگ انتخاب کن تا روی همین گوشی به لایه‌هاش جدا بشه. هیچ چیزی آپلود نمیشه."
                        )

                    case .working(let progress):
                        workingCard(progress)

                    case .ready:
                        StudioView(
                            studio: vm.studio,
                            engine: vm.studio.engine
                        )

                        HStack(spacing: 10) {
                            Button {
                                vm.refreshProjects()
                                showProjects = true
                            } label: {
                                Label("پروژه‌ها", systemImage: "folder")
                            }
                            .buttonStyle(.bordered)

                            Button("آهنگ جدید") {
                                vm.newSong()
                                showPicker = true
                            }
                            .buttonStyle(.bordered)
                        }

                    case .failed(let message):
                        pickerCard(
                            message: message,
                            isError: true
                        )
                    }
                }
                .padding()
            }
            .background(Theme.background.ignoresSafeArea())
            .navigationTitle("Starshit Music")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .fileImporter(
                isPresented: $showPicker,
                allowedContentTypes: [.audio],
                allowsMultipleSelection: false
            ) {
                vm.handlePicked($0)
            }
            .sheet(isPresented: $showProjects) {
                NavigationStack {
                    List(vm.savedProjects) { project in
                        Button {
                            vm.openProject(project)
                            showProjects = false
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(project.name)
                                    .lineLimit(1)
                                Text("BPM \(Int(project.bpm)) · \(project.tracks.count) تراک")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .navigationTitle("پروژه‌های ذخیره‌شده")
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("بستن") {
                                showProjects = false
                            }
                        }
                    }
                }
            }
            .onChange(of: scenePhase) { newPhase in
                if newPhase == .background {
                    Task { await vm.studio.prepareForBackground() }
                } else if newPhase == .inactive {
                    vm.studio.saveImmediately()
                }
            }
        }
    }

    // MARK: - Picker Card

    private func pickerCard(
        message: String,
        isError: Bool = false
    ) -> some View {

        VStack(spacing: 14) {

            Text(message)
                .foregroundStyle(
                    isError ? Color.red : Color.secondary
                )
                .multilineTextAlignment(.center)

            Button {
                showPicker = true
            } label: {
                Label(
                    "انتخاب آهنگ",
                    systemImage: "music.note.list"
                )
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)

            if !vm.savedProjects.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("پروژه‌های ذخیره‌شده")
                        .font(.subheadline.weight(.semibold))

                    ForEach(Array(vm.savedProjects.prefix(10))) { project in
                        Button {
                            vm.openProject(project)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(project.name)
                                        .lineLimit(1)
                                    Text("BPM \(Int(project.bpm)) · \(project.tracks.count) تراک")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.bordered)
                    }

                    if vm.savedProjects.count > 10 {
                        Text("۱۰ پروژهٔ اخیر نمایش داده شده‌اند.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding()
        .studioCard()
    }

    // MARK: - Working Card

    private func workingCard(_ progress: Double) -> some View {

        VStack(spacing: 12) {

            ProgressView(value: progress)

            Text("در حال جداسازی… \(Int(progress * 100))٪")

            Text("روی گوشی پردازش میشه و چند دقیقه طول می‌کشه. اپ رو باز و صفحه رو روشن نگه دار.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding()
        .studioCard()
    }
}
