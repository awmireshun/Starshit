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
    let studio = StudioViewModel()

    private var songTitle = ""

    init() {
        lastProject = ProjectStore.shared.lastProject()
    }

    var isReady: Bool {
        if case .ready = phase { return true }
        return false
    }

    func openLast() {
        guard let project = lastProject else { return }
        do {
            try studio.open(project)
            phase = .ready
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    func newSong() {
        Task { @MainActor in
            await studio.stopEverything()
            lastProject = ProjectStore.shared.lastProject()
            phase = .idle
        }
    }

    func handlePicked(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error): phase = .failed(error.localizedDescription)
        case .success(let urls): if let url = urls.first { start(url) }
        }
    }

    private func start(_ picked: URL) {
        // Hold the security-scoped access before awaiting recording finalization.
        let accessed = picked.startAccessingSecurityScopedResource()
        Task { @MainActor in
            await studio.stopEverything()
            beginSeparation(picked, accessAlreadyStarted: accessed)
        }
    }

    private func beginSeparation(_ picked: URL, accessAlreadyStarted accessed: Bool) {
        phase = .working(0)
        songTitle = picked.deletingPathExtension().lastPathComponent
        UIApplication.shared.isIdleTimerDisabled = true   // keep the screen on while processing

        let work = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

        Task.detached(priority: .userInitiated) { [weak self] in
            defer {
                if accessed { picked.stopAccessingSecurityScopedResource() }
                try? FileManager.default.removeItem(at: work)
            }
            do {
                try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
                let local = work.appendingPathComponent("input." + picked.pathExtension)
                try FileManager.default.copyItem(at: picked, to: local)
                let separator = try Separator()
                let urls = try separator.separate(inputURL: local, outputDir: work) { p in
                    Task { @MainActor in self?.phase = .working(p) }
                }
                try? FileManager.default.removeItem(at: local)
                await self?.finish(urls)
            } catch {
                await self?.fail(error)
            }
        }
    }

    private func finish(_ urls: [Stem: URL]) {
        UIApplication.shared.isIdleTimerDisabled = false
        do {
            try studio.createProject(name: songTitle, stemURLs: urls)
            phase = .ready
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    private func fail(_ error: Error) {
        UIApplication.shared.isIdleTimerDisabled = false
        phase = .failed(error.localizedDescription)
    }
}

struct ContentView: View {
    @StateObject private var vm = AppViewModel()
    @State private var showPicker = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    if !vm.isReady {
                        Image("Logo")
                            .resizable()
                            .scaledToFit()
                            .frame(maxHeight: 240)
                            .blendMode(.screen)   // the logo's black background becomes transparent
                    }
                    switch vm.phase {
                    case .idle:
                        pickerCard(message: "یه آهنگ انتخاب کن تا روی همین گوشی به لایه‌هاش جدا بشه. هیچ چیزی آپلود نمیشه.")
                    case .working(let p):
                        workingCard(p)
                    case .ready:
                        StudioView(studio: vm.studio, engine: vm.studio.engine)
                        Button("آهنگ جدید") { vm.newSong(); showPicker = true }
                            .buttonStyle(.bordered)
                    case .failed(let message):
                        pickerCard(message: message, isError: true)
                    }
                }
                .padding()
            }
            .background(Theme.background.ignoresSafeArea())
            .navigationTitle("Starshit Music")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .fileImporter(isPresented: $showPicker, allowedContentTypes: [.audio], allowsMultipleSelection: false) {
                vm.handlePicked($0)
            }
        }
    }

    private func pickerCard(message: String, isError: Bool = false) -> some View {
        VStack(spacing: 14) {
            Text(message)
                .foregroundStyle(isError ? Color.red : Color.secondary)
                .multilineTextAlignment(.center)
            Button { showPicker = true } label: {
                Label("انتخاب آهنگ", systemImage: "music.note.list").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)

            if let last = vm.lastProject {
                Button { vm.openLast() } label: {
                    Label("ادامه پروژه: \(last.name)", systemImage: "folder").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }
        }
        .padding()
        .studioCard()
    }

    private func workingCard(_ p: Double) -> some View {
        VStack(spacing: 12) {
            ProgressView(value: p)
            Text("در حال جداسازی… \(Int(p * 100))٪")
            Text("روی گوشی پردازش میشه و چند دقیقه طول می‌کشه. اپ رو باز و صفحه رو روشن نگه دار.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding()
        .studioCard()
    }
}
