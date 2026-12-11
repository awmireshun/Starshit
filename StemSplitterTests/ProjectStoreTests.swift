import Foundation
import XCTest
@testable import StarshitMusic

final class ProjectStoreTests: XCTestCase {
    func testCreateSaveAndReloadProjectPreservesSettings() throws {
        let store = ProjectStore.shared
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
}
