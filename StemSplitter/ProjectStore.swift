
import AVFoundation
import Foundation

enum StoreError: LocalizedError {
    case unsupportedAudio(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedAudio(let name):
            return "فرمت فایل صوتی پشتیبانی نمی‌شود (باید ۴۴.۱kHz استریو باشد): \(name)"
        }
    }
}

final class ProjectStore {

    static let shared: ProjectStore = {
        let documents = FileManager.default.urls(
            for: .documentDirectory,
            in: .userDomainMask
        )[0]
        return ProjectStore(
            root: documents.appendingPathComponent(
                "Projects",
                isDirectory: true
            )
        )
    }()

    private let fm: FileManager
    let root: URL

    /// Injectable root keeps storage tests isolated from the user's real projects.
    init(root: URL, fileManager: FileManager = .default) {
        self.fm = fileManager
        self.root = root
        try? fm.createDirectory(
            at: root,
            withIntermediateDirectories: true
        )
    }

    func folder(for id: UUID) -> URL {
        root.appendingPathComponent(
            id.uuidString,
            isDirectory: true
        )
    }

    func audioFolder(for id: UUID) -> URL {
        folder(for: id).appendingPathComponent(
            "Audio",
            isDirectory: true
        )
    }

    private func jsonURL(_ id: UUID) -> URL {
        folder(for: id).appendingPathComponent("project.json")
    }

    func createProject(name: String) throws -> Project {

        let project = Project(name: name)

        do {
            try fm.createDirectory(
                at: audioFolder(for: project.id),
                withIntermediateDirectories: true
            )

            try save(project)

            return project

        } catch {
            try? fm.removeItem(at: folder(for: project.id))
            throw error
        }
    }

    func deleteProjectFiles(_ projectID: UUID) throws {

        let projectFolder = folder(for: projectID)

        if fm.fileExists(atPath: projectFolder.path) {
            try fm.removeItem(at: projectFolder)
        }
    }

    func save(_ project: Project) throws {

        let encoder = JSONEncoder()

        encoder.outputFormatting = [
            .prettyPrinted,
            .sortedKeys
        ]

        encoder.dateEncodingStrategy = .iso8601

        try encoder.encode(project).write(
            to: jsonURL(project.id),
            options: .atomic
        )
    }

    func load(url: URL) throws -> Project {

        let decoder = JSONDecoder()

        decoder.dateDecodingStrategy = .iso8601

        return try decoder.decode(
            Project.self,
            from: Data(contentsOf: url)
        )
    }

    func allProjects() -> [Project] {
        guard let directories = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil
        ) else {
            return []
        }

        let candidates: [(URL, Date)] = directories.compactMap { directory in
            let json = directory.appendingPathComponent("project.json")
            guard let date = (
                try? json.resourceValues(forKeys: [.contentModificationDateKey])
            )?.contentModificationDate else {
                return nil
            }
            return (json, date)
        }

        return candidates
            .sorted { $0.1 > $1.1 }
            .compactMap { try? load(url: $0.0) }
    }

    func lastProject() -> Project? {
        allProjects().first
    }

    func importAudio(
        from url: URL,
        projectID: UUID
    ) throws -> AudioAsset {

        let frames: Int64

        do {
            let file = try AVAudioFile(forReading: url)

            guard file.processingFormat.sampleRate == 44_100,
                  file.processingFormat.channelCount == 2,
                  file.length > 0 else {

                throw StoreError.unsupportedAudio(
                    url.lastPathComponent
                )
            }

            frames = file.length
        }

        let id = UUID()

        let ext = url.pathExtension.isEmpty
            ? "wav"
            : url.pathExtension

        let name = "\(id.uuidString).\(ext)"

        try fm.moveItem(
            at: url,
            to: audioFolder(for: projectID)
                .appendingPathComponent(name)
        )

        return AudioAsset(
            id: id,
            fileName: name,
            frames: frames
        )
    }
}
