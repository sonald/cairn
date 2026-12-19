import XCTest
@testable import Cairn

final class SessionRecoveryTests: XCTestCase {
    @MainActor
    func testProtectedSession() throws {
        let id = UUID().uuidString
        let file = URL.applicationSupportDirectory.appending(path: "Reading/\(id).json")
        defer {
            let paths = try? FileManager.default.contentsOfDirectory(at: file.deletingLastPathComponent(),
                                                                    includingPropertiesForKeys: nil)
            for path in paths ?? [] where path.lastPathComponent.hasPrefix(id) {
                try? FileManager.default.removeItem(at: path)
            }
        }
        func open() -> Workspace {
            Workspace(root: .temporaryDirectory, id: id, name: "Test", scoped: false)
        }
        let project = open()
        XCTAssertNil(project.readingProblem)
        let spot = Location(path: "main.rs")
        project.state.bookmarkNotes = [spot: "Keep me"]
        project.save()
        let good = try Data(contentsOf: file)
        // A directory in place of the file produces an I/O failure even under a privileged runner.
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        let unavailable = open()
        XCTAssertNotNil(unavailable.readingProblem)
        XCTAssertFalse(unavailable.canRestore)
        unavailable.save()
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        try FileManager.default.removeItem(at: file)
        let missing = open()
        XCTAssertTrue(missing.canRestore)
        missing.close()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        try good.write(to: file)
        unavailable.readSession()
        XCTAssertNil(unavailable.readingProblem)
        XCTAssertEqual(unavailable.state.bookmarkNotes?[spot], "Keep me")
        let damaged = Data(good.prefix(8))
        try damaged.write(to: file)
        let blocked = open()
        XCTAssertNotNil(blocked.readingProblem)
        blocked.save()
        blocked.close()
        XCTAssertEqual(try Data(contentsOf: file), damaged)
        let reopened = open()
        XCTAssertTrue(reopened.canRestore)
        reopened.readSession(restore: true)
        XCTAssertNil(reopened.readingProblem)
        XCTAssertEqual(reopened.state.bookmarkNotes?[spot], "Keep me")
        let files = try FileManager.default.contentsOfDirectory(at: file.deletingLastPathComponent(),
                                                                includingPropertiesForKeys: nil)
        let archive = try XCTUnwrap(files.first { $0.lastPathComponent.hasPrefix(id) && $0.pathExtension == "corrupt" })
        XCTAssertEqual(try Data(contentsOf: archive), damaged)
        let future = Data(#"{"schemaVersion":2}"#.utf8)
        try future.write(to: file)
        let unsupported = open()
        XCTAssertFalse(unsupported.canRestore)
        unsupported.close()
        XCTAssertEqual(try Data(contentsOf: file), future)
        try good.write(to: file)
        unsupported.readSession()
        XCTAssertNil(unsupported.readingProblem)
        XCTAssertEqual(unsupported.state.bookmarkNotes?[spot], "Keep me")
    }
}
