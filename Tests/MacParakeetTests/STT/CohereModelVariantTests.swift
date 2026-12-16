import FluidAudio
import XCTest

@testable import MacParakeetCore

final class CohereModelVariantTests: XCTestCase {
    private let gib: UInt64 = 1024 * 1024 * 1024

    // MARK: - FluidAudio mapping

    func testMarch2026KeepsTheFilesItLoadedBeforeFluidAudio018() {
        // FluidAudio 0.18 moved the default 03-2026 download set to the v3
        // decoder; MacParakeet loads the v2 decoder, so it must ask for "v2".
        let variant = CohereModelVariant.march2026
        XCTAssertEqual(variant.downloadVariant, "v2")
        XCTAssertEqual(Set(variant.requiredCacheFiles), ModelNames.CohereTranscribe.requiredModelsV2)
        XCTAssertEqual(variant.fluidAudioModel, .transcribeMarch2026)
        guard case .v2 = variant.decoderVariant else {
            return XCTFail("03-2026 must keep the v2 decoder, got \(variant.decoderVariant)")
        }
        // Same cache folder as before the 2.0 checkpoints, so existing
        // downloads stay valid without a re-download.
        XCTAssertEqual(variant.repo, .cohereTranscribeCoreml)
    }

    func testTwoPointOhCheckpointsUseTheWordTimestampSetAndTheV4Decoder() {
        for variant in [CohereModelVariant.transcribe2Nano, .transcribe2] {
            // Never "base": it fetches the pre-#1242 files (FluidAudio #1272).
            XCTAssertNil(variant.downloadVariant, variant.rawValue)
            XCTAssertEqual(
                Set(variant.requiredCacheFiles),
                ModelNames.CohereTranscribe.requiredModelsWithWordTimestamps,
                variant.rawValue
            )
            guard case .v4 = variant.decoderVariant else {
                return XCTFail("\(variant.rawValue) must use the v4 decoder, got \(variant.decoderVariant)")
            }
            XCTAssertTrue(variant.providesWordTimestamps)
        }
        XCTAssertEqual(CohereModelVariant.transcribe2Nano.fluidAudioModel, .transcribe2Nano)
        XCTAssertEqual(CohereModelVariant.transcribe2.fluidAudioModel, .transcribe2)
    }

    func testEachCheckpointHasItsOwnCacheFolderAndCLIModelID() {
        XCTAssertEqual(Set(CohereModelVariant.allCases.map(\.repo.folderName)).count, CohereModelVariant.allCases.count)
        XCTAssertEqual(
            CohereModelVariant.allCases.map(\.cliModelID),
            ["cohere-transcribe", "cohere-transcribe-2-nano", "cohere-transcribe-2"]
        )
    }

    // MARK: - Cache completeness

    func testTwoPointOhCacheIsIncompleteWithoutTheAlignmentFiles() throws {
        let cacheRoot = try makeCacheRoot()
        defer { try? FileManager.default.removeItem(at: cacheRoot) }
        try createEntries(
            [
                ModelNames.CohereTranscribe.encoderV3CompiledFile,
                ModelNames.CohereTranscribe.decoderCacheExternalV4CompiledFile,
                ModelNames.CohereTranscribe.vocab,
            ],
            in: cacheRoot
        )
        XCTAssertFalse(CohereTranscribeEngine.isModelCached(cacheRoot: cacheRoot, variant: .transcribe2Nano))

        try createEntries(
            [ModelNames.CohereTranscribe.alignmentHeadCompiledFile, ModelNames.CohereTranscribe.alignmentTokenizer],
            in: cacheRoot
        )
        XCTAssertTrue(CohereTranscribeEngine.isModelCached(cacheRoot: cacheRoot, variant: .transcribe2Nano))
        XCTAssertNoThrow(try CohereTranscribeEngine.requireModelCached(cacheRoot: cacheRoot, variant: .transcribe2))
    }

    func testBaseVariantTwoPointOhCacheDoesNotReadAsReady() throws {
        // What a `variant: "base"` download leaves behind (FluidAudio #1272).
        let cacheRoot = try makeCacheRoot()
        defer { try? FileManager.default.removeItem(at: cacheRoot) }
        try createEntries(Array(ModelNames.CohereTranscribe.requiredModels), in: cacheRoot)

        XCTAssertFalse(CohereTranscribeEngine.isModelCached(cacheRoot: cacheRoot, variant: .transcribe2Nano))
        XCTAssertThrowsError(
            try CohereTranscribeEngine.requireModelCached(cacheRoot: cacheRoot, variant: .transcribe2Nano)
        ) {
            error in
            guard case STTError.engineStartFailed(let reason) = error else {
                return XCTFail("Expected engineStartFailed, got \(error)")
            }
            XCTAssertTrue(reason.contains("models download cohere-transcribe-2-nano"), reason)
        }
    }

    func testMarch2026CacheFromFluidAudio017StillReadsAsReady() throws {
        let cacheRoot = try makeCacheRoot()
        defer { try? FileManager.default.removeItem(at: cacheRoot) }
        try createEntries(Array(ModelNames.CohereTranscribe.requiredModelsV2), in: cacheRoot)

        XCTAssertTrue(CohereTranscribeEngine.isModelCached(cacheRoot: cacheRoot, variant: .march2026))
        XCTAssertFalse(CohereTranscribeEngine.isModelCached(cacheRoot: cacheRoot, variant: .transcribe2Nano))
    }

    // MARK: - Word timings

    func testTimestampedWordsPreferTokenTimings() {
        let result = CoherePipeline.TranscriptionResult(
            text: "Hello, world.",
            tokenIds: [],
            encoderSeconds: 0,
            decoderSeconds: 0,
            totalSeconds: 0,
            cappedWindows: 0,
            wordTimings: [
                WordTiming(word: "Hello,", startTime: 0.04, endTime: 0.51),
                WordTiming(word: "world.", startTime: 0.71, endTime: 1.2),
            ],
            tokenTimings: [
                TokenTiming(token: "▁Hello,", tokenId: -1, startTime: 0.04, endTime: 0.5104, confidence: 0.75),
                TokenTiming(token: "▁world.", tokenId: -1, startTime: 0.71, endTime: 1.2, confidence: 0.5),
            ]
        )

        let words = CohereTranscribeEngine.timestampedWords(from: result)

        XCTAssertEqual(words.map(\.word), ["Hello,", "world."])
        XCTAssertEqual(words.map(\.startMs), [40, 710])
        XCTAssertEqual(words.map(\.endMs), [510, 1200])
        XCTAssertEqual(words.map(\.confidence), [0.75, 0.5])
    }

    func testTimestampedWordsFallBackToWordTimingsWithoutAScore() {
        let result = CoherePipeline.TranscriptionResult(
            text: "Hi there",
            tokenIds: [],
            encoderSeconds: 0,
            decoderSeconds: 0,
            totalSeconds: 0,
            cappedWindows: 0,
            wordTimings: [
                WordTiming(word: " Hi", startTime: -0.01, endTime: 0.2),
                WordTiming(word: "   ", startTime: 0.2, endTime: 0.3),
                WordTiming(word: "there", startTime: 0.3, endTime: 0.6),
            ]
        )

        let words = CohereTranscribeEngine.timestampedWords(from: result)

        XCTAssertEqual(words.map(\.word), ["Hi", "there"])
        XCTAssertEqual(words.map(\.startMs), [0, 300])
        XCTAssertEqual(words.map(\.confidence), [0, 0])
    }

    func testTimestampedWordsAreEmptyWithoutAlignment() {
        let result = CoherePipeline.TranscriptionResult(
            text: "plain",
            tokenIds: [],
            encoderSeconds: 0,
            decoderSeconds: 0,
            totalSeconds: 0,
            cappedWindows: 0
        )
        XCTAssertTrue(CohereTranscribeEngine.timestampedWords(from: result).isEmpty)
    }

    // MARK: - Stored engine variants

    func testEngineVariantRoundTripsThroughTelemetryVariantIDs() {
        XCTAssertEqual(CohereModelVariant.fromEngineVariant("ane"), .march2026)
        XCTAssertEqual(CohereModelVariant.fromEngineVariant("gpu"), .march2026)
        XCTAssertEqual(CohereModelVariant.fromEngineVariant("2.0-nano-ane"), .transcribe2Nano)
        XCTAssertEqual(CohereModelVariant.fromEngineVariant("2.0-gpu"), .transcribe2)
        XCTAssertNil(CohereModelVariant.fromEngineVariant(nil))
        XCTAssertNil(CohereModelVariant.fromEngineVariant("v3"))
        XCTAssertEqual(
            Set(CohereModelVariant.allTelemetryVariantIDs),
            ["ane", "gpu", "2.0-nano-ane", "2.0-nano-gpu", "2.0-ane", "2.0-gpu"]
        )
    }

    // MARK: - Preference

    func testUnsetPreferenceDefaultsTo032026WhenItFitsAndNanoOtherwise() throws {
        let defaults = try makeDefaults()
        XCTAssertEqual(
            SpeechEnginePreference.cohereModelVariant(defaults: defaults, physicalMemoryBytes: 16 * gib), .march2026
        )
        XCTAssertEqual(
            SpeechEnginePreference.cohereModelVariant(defaults: defaults, physicalMemoryBytes: 32 * gib), .march2026
        )
        XCTAssertEqual(
            SpeechEnginePreference.cohereModelVariant(defaults: defaults, physicalMemoryBytes: 8 * gib),
            .transcribe2Nano
        )
    }

    func testStoredPreferenceWinsOverTheMemoryDefault() throws {
        let defaults = try makeDefaults()
        SpeechEnginePreference.saveCohereModelVariant(.transcribe2, defaults: defaults)
        XCTAssertEqual(
            SpeechEnginePreference.cohereModelVariant(defaults: defaults, physicalMemoryBytes: 8 * gib), .transcribe2
        )

        defaults.set("not-a-checkpoint", forKey: SpeechEnginePreference.cohereModelVariantKey)
        XCTAssertEqual(
            SpeechEnginePreference.cohereModelVariant(defaults: defaults, physicalMemoryBytes: 32 * gib), .march2026
        )
    }

    // MARK: - Helpers

    private func makeDefaults() throws -> UserDefaults {
        let suiteName = makeIsolatedDefaultsSuite("cohere-model-variant-")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    private func makeCacheRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("cohere-variant-cache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func createEntries(_ names: [String], in root: URL) throws {
        for name in names {
            let url = root.appendingPathComponent(name)
            if name.hasSuffix(".mlmodelc") {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            } else {
                try "{}".write(to: url, atomically: true, encoding: .utf8)
            }
        }
    }
}
