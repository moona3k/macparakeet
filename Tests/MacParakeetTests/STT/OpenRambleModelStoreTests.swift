import Foundation
import XCTest

@testable import MacParakeetCore

final class OpenRambleModelStoreTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func writeSparseModel(at url: URL) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(OpenRambleModelStore.modelBytes))
    }

    func testIncompleteCacheIsNotInstalled() throws {
        let directory = try temporaryDirectory()
        XCTAssertFalse(OpenRambleModelStore.installed(at: directory))

        try OpenRambleModelStore.modelSHA256.write(
            to: directory.appendingPathComponent(".sha256"), atomically: true, encoding: .utf8)
        XCTAssertFalse(OpenRambleModelStore.installed(at: directory))

        try Data("partial".utf8).write(to: directory.appendingPathComponent(OpenRambleModelStore.modelFilename))
        XCTAssertFalse(OpenRambleModelStore.installed(at: directory))
    }

    func testCompleteCacheRequiresMatchingStampAndSize() throws {
        let directory = try temporaryDirectory()
        try writeSparseModel(at: directory.appendingPathComponent(OpenRambleModelStore.modelFilename))
        try OpenRambleModelStore.modelSHA256.write(
            to: directory.appendingPathComponent(".sha256"), atomically: true, encoding: .utf8)
        XCTAssertTrue(OpenRambleModelStore.installed(at: directory))

        try "stale".write(
            to: directory.appendingPathComponent(".sha256"), atomically: true, encoding: .utf8)
        XCTAssertFalse(OpenRambleModelStore.installed(at: directory))

        // A valid stamp with the wrong byte count must still be rejected.
        try OpenRambleModelStore.modelSHA256.write(
            to: directory.appendingPathComponent(".sha256"), atomically: true, encoding: .utf8)
        try Data("short".utf8).write(
            to: directory.appendingPathComponent(OpenRambleModelStore.modelFilename))
        XCTAssertFalse(OpenRambleModelStore.installed(at: directory))
    }

    func testCorruptInstallPreservesExistingCache() throws {
        let directory = try temporaryDirectory()
        let destination = directory.appendingPathComponent("installed")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let marker = destination.appendingPathComponent("previous")
        try Data("valid previous install".utf8).write(to: marker)

        let short = directory.appendingPathComponent("short.gguf")
        try Data("corrupt".utf8).write(to: short)
        XCTAssertThrowsError(try OpenRambleModelStore.installModel(at: short, to: destination))

        // Same byte count, wrong contents: exercise the SHA-256 path that the
        // pinned-hash guarantee depends on.
        let sameSize = directory.appendingPathComponent("sameSize.gguf")
        try writeSparseModel(at: sameSize)
        XCTAssertThrowsError(try OpenRambleModelStore.installModel(at: sameSize, to: destination))
        XCTAssertEqual(try Data(contentsOf: marker), Data("valid previous install".utf8))
    }

    func testConcurrentInstallsShareOneOperation() async throws {
        let counter = OpenRambleInstallCounter()
        let installation = ModelInstallation { progress in
            await counter.increment()
            try await Task.sleep(nanoseconds: 300_000_000)
            progress(1)
        }
        let first = Task { try await installation.install { _ in } }
        let second = Task { try await installation.install { _ in } }
        try await first.value
        try await second.value
        let count = await counter.value
        XCTAssertEqual(count, 1)
    }

    func testVariantIdentityAndCapabilities() {
        XCTAssertEqual(ParakeetModelVariant.openRamble.rawValue, "openramble")
        XCTAssertNil(ParakeetModelVariant.openRamble.asrModelVersion)
        XCTAssertFalse(ParakeetModelVariant.openRamble.usesUnifiedEngine)
        XCTAssertTrue(ParakeetModelVariant.openRamble.usesOpenRambleEngine)
        XCTAssertFalse(ParakeetModelVariant.openRamble.isEnglishOnly)

        let capabilities = SpeechEngineCapabilityRegistry.capabilities(for: .parakeet(.openRamble))
        XCTAssertFalse(capabilities.supportsNativeLiveDictation)
        XCTAssertFalse(capabilities.supportsTailPreview)
        XCTAssertTrue(capabilities.providesWordTimestamps)
        XCTAssertFalse(capabilities.supportsCustomVocabulary)
        // Meeting live preview transcribes one chunk per batch call, which
        // this engine supports; only dictation tail preview is off.
        XCTAssertTrue(capabilities.supportsMeetingLivePreview)
        XCTAssertEqual(capabilities.supportedLanguages.mode, .automatic)
        XCTAssertEqual(capabilities.modelLifecycle.variantID, "openramble")
        XCTAssertEqual(capabilities.telemetryIdentity.engineVariant, .fixed("openramble"))
    }

    /// Opt-in real download; never runs in CI. Set OPENRAMBLE_LIVE_INSTALL=1.
    func testLiveInstallation() async throws {
        guard ProcessInfo.processInfo.environment["OPENRAMBLE_LIVE_INSTALL"] == "1" else {
            throw XCTSkip("Set OPENRAMBLE_LIVE_INSTALL=1 to download and verify the real GGUF")
        }
        try await OpenRambleModelStore.download()
        XCTAssertTrue(OpenRambleModelStore.isInstalled)
    }
}

private actor OpenRambleInstallCounter {
    private(set) var value = 0
    func increment() { value += 1 }
}
