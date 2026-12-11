import Foundation
import XCTest
@testable import StarshitMusic

final class ProjectStoreTests: XCTestCase {
    func testCreateSaveAndReloadProjectPreservesSettings() throws {
        let store = try makeStore()
        defer { try? FileManager.default.removeItem(at: store.root) }
        let project = try store.createProject(
            name: "Store test \\(UUID().uuidString)"
        )
        defer {
            try? store.deleteProjectFiles(project.id)
        }

        var updated = project
        updated.masterVolume = 0.42
        updated.bpm = 98
        updated.latencyOffsetMs = -3.5
        try store.save(updated)

        let projectURL = store.folder(for: project.id)
            .appendingPathComponent("project.json")
        let loaded = try store.load(url: projectURL)

        XCTAssertEqual(loaded.id, project.id)
        XCTAssertEqual(loaded.name, project.name)
        XCTAssertEqual(loaded.masterVolume, 0.42, accuracy: 0.0001)
        XCTAssertEqual(loaded.bpm, 98, accuracy: 0.0001)
        XCTAssertEqual(loaded.latencyOffsetMs, -3.5, accuracy: 0.0001)
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: store.audioFolder(for: project.id).path
            )
        )
    }
    func testAllProjectsSkipsCorruptNewestProjectAndFindsLatestValidOne() throws {
        let store = try makeStore()
        defer { try? FileManager.default.removeItem(at: store.root) }
        let valid = try store.createProject(
            name: "Library valid \(UUID().uuidString)"
        )
        let corrupt = try store.createProject(
            name: "Library corrupt \(UUID().uuidString)"
        )
        defer {
            try? store.deleteProjectFiles(valid.id)
            try? store.deleteProjectFiles(corrupt.id)
        }

        let corruptURL = store.folder(for: corrupt.id)
            .appendingPathComponent("project.json")
        try Data("not valid json".utf8).write(to: corruptURL)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: 10)],
            ofItemAtPath: corruptURL.path
        )

        let projects = store.allProjects()

        XCTAssertFalse(projects.contains(where: { $0.id == corrupt.id }))
        XCTAssertTrue(projects.contains(where: { $0.id == valid.id }))
        XCTAssertEqual(store.lastProject()?.id, valid.id)
    }

    private func makeStore() throws -> ProjectStore {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "StarshitProjectStore-\(UUID().uuidString)",
                isDirectory: true
            )
        return ProjectStore(root: root)
    }

}
