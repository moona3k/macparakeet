import Foundation
import XCTest

@testable import MacParakeetCore

final class ImportedRecordingCleanupTests: XCTestCase {
    func testDeletingAnImportKeepsOtherRecordingsAndTheOriginalFile() throws {
        let manager = FileManager.default
        let fixture = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let imports = fixture.appendingPathComponent("imported-recordings", isDirectory: true)
        let drop = imports.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: drop, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: fixture) }

        let original = fixture.appendingPathComponent("Memo.m4a")
        let first = drop.appendingPathComponent("Memo.m4a")
        let second = drop.appendingPathComponent("Other Memo.m4a")
        try Data([1]).write(to: original)
        try manager.copyItem(at: original, to: first)
        try Data([2]).write(to: second)

        try TranscriptionAssetCleanup.removeImportedRecording(
            at: original, fileManager: manager, importsDirectory: imports)
        XCTAssertTrue(manager.fileExists(atPath: original.path))

        try TranscriptionAssetCleanup.removeImportedRecording(
            at: first, fileManager: manager, importsDirectory: imports)
        XCTAssertFalse(manager.fileExists(atPath: first.path))
        XCTAssertTrue(manager.fileExists(atPath: second.path))

        try TranscriptionAssetCleanup.removeImportedRecording(
            at: second, fileManager: manager, importsDirectory: imports)
        XCTAssertFalse(manager.fileExists(atPath: drop.path))
        XCTAssertTrue(manager.fileExists(atPath: original.path))
    }

    func testDeletingASymlinkedImportRemovesOnlyTheLink() throws {
        let manager = FileManager.default
        let fixture = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let imports = fixture.appendingPathComponent("imported-recordings", isDirectory: true)
        let drop = imports.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: drop, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: fixture) }

        let outside = fixture.appendingPathComponent("Original.m4a")
        try Data([1]).write(to: outside)
        let link = drop.appendingPathComponent("Memo.m4a")
        try manager.createSymbolicLink(at: link, withDestinationURL: outside)

        try TranscriptionAssetCleanup.removeImportedRecording(
            at: link, fileManager: manager, importsDirectory: imports)
        XCTAssertTrue(manager.fileExists(atPath: outside.path))
        XCTAssertNil(try? manager.destinationOfSymbolicLink(atPath: link.path))
    }

    func testSweepRemovesOnlyUnclaimedCopiesInsideTheImportsFolder() throws {
        let manager = FileManager.default
        let fixture = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let imports = fixture.appendingPathComponent("imported-recordings", isDirectory: true)
        let drop = imports.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let foreign = fixture.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: drop, withIntermediateDirectories: true)
        try manager.createDirectory(at: foreign, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: fixture) }

        let claimed = drop.appendingPathComponent("Claimed.m4a")
        let abandoned = drop.appendingPathComponent("Abandoned.m4a")
        let elsewhere = foreign.appendingPathComponent("Elsewhere.m4a")
        for file in [claimed, abandoned, elsewhere] { try Data([1]).write(to: file) }

        TranscriptionAssetCleanup.removeUnclaimedImportedRecordings(
            in: foreign, importsDirectory: imports, fileManager: manager
        ) { _ in false }
        XCTAssertTrue(manager.fileExists(atPath: elsewhere.path))

        TranscriptionAssetCleanup.removeUnclaimedImportedRecordings(
            in: drop, importsDirectory: imports, fileManager: manager
        ) { $0.hasSuffix("/Claimed.m4a") }
        XCTAssertTrue(manager.fileExists(atPath: claimed.path))
        XCTAssertFalse(manager.fileExists(atPath: abandoned.path))

        TranscriptionAssetCleanup.removeUnclaimedImportedRecordings(
            in: drop, importsDirectory: imports, fileManager: manager
        ) { _ in false }
        XCTAssertFalse(manager.fileExists(atPath: drop.path))
    }
}
