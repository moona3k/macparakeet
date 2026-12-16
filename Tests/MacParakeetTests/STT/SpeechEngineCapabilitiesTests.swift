import XCTest
@testable import MacParakeetCore

final class SpeechEngineCapabilitiesTests: XCTestCase {
    func testRegistryHasOneRowForEveryEngineVariant() {
        XCTAssertEqual(
            Set(SpeechEngineCapabilityRegistry.all.map(\.key)),
            Set(SpeechEngineVariantKey.allCases)
        )
    }

    func testRegistryLookupIsTotalForEveryEngineVariant() {
        for key in SpeechEngineVariantKey.allCases {
            XCTAssertNotNil(
                SpeechEngineCapabilityRegistry.capabilitiesIfPresent(for: key),
                "Missing capabilities row for \(key)"
            )
        }
    }

    func testNativeLiveDictationClaimsMatchNativeStreamingVariants() {
        let liveKeys = Set(SpeechEngineVariantKey.allCases.filter {
            SpeechEngineCapabilityRegistry.capabilities(for: $0).supportsNativeLiveDictation
        })

        XCTAssertEqual(liveKeys, Set([
            .parakeet(.unified),
            .nemotron(.multilingual1120),
            .nemotron(.english1120),
        ]))
    }

    func testCustomVocabularyClaimsMatchParakeetTDTVariants() {
        let customVocabularyKeys = Set(SpeechEngineVariantKey.allCases.filter {
            SpeechEngineCapabilityRegistry.capabilities(for: $0).supportsCustomVocabulary
        })

        XCTAssertEqual(customVocabularyKeys, Set([
            .parakeet(.v2),
            .parakeet(.v3),
        ]))
    }

    func testCustomVocabularyPresentationReadsCapabilitySupport() {
        let tdtStatus = CustomVocabularyBoostingPresentation.status(
            for: SpeechEngineCapabilityRegistry.capabilities(for: .parakeet(.v3)),
            recognitionBoostingEnabled: true
        )
        XCTAssertEqual(tdtStatus.title, "Recognition boosting on")
        XCTAssertTrue(tdtStatus.detail.contains("Parakeet TDT"))

        let pausedTDTStatus = CustomVocabularyBoostingPresentation.status(
            for: SpeechEngineCapabilityRegistry.capabilities(for: .parakeet(.v3)),
            recognitionBoostingEnabled: false
        )
        XCTAssertEqual(pausedTDTStatus.title, "Clean corrections only")
        XCTAssertTrue(pausedTDTStatus.detail.contains("paused"))

        let unifiedStatus = CustomVocabularyBoostingPresentation.status(
            for: SpeechEngineCapabilityRegistry.capabilities(for: .parakeet(.unified))
        )
        XCTAssertEqual(unifiedStatus.title, "Clean corrections only")
        XCTAssertTrue(unifiedStatus.detail.contains("Parakeet English (Unified)"))

        let cohereStatus = CustomVocabularyBoostingPresentation.status(
            for: SpeechEngineCapabilityRegistry.capabilities(for: .cohere(.march2026))
        )
        XCTAssertEqual(cohereStatus.title, "Clean corrections only")
        XCTAssertTrue(cohereStatus.detail.contains("Cohere"))
    }

    func testCustomVocabularyPresentationFallsBackToUnsupportedWhenCapabilitiesAreMissing() {
        let status = CustomVocabularyBoostingPresentation.status(for: Optional<SpeechEngineCapabilities>.none)

        XCTAssertEqual(status.title, "Clean corrections only")
        XCTAssertTrue(status.detail.contains("does not support recognition-time vocabulary boosting"))
    }

    func testCapabilityFactsPreserveCurrentEngineContracts() {
        let parakeetV3 = SpeechEngineCapabilityRegistry.capabilities(for: .parakeet(.v3))
        XCTAssertTrue(parakeetV3.supportsTailPreview)
        XCTAssertTrue(parakeetV3.providesWordTimestamps)
        XCTAssertTrue(parakeetV3.supportsMeetingLivePreview)
        XCTAssertTrue(parakeetV3.supportsCustomVocabulary)
        XCTAssertEqual(parakeetV3.supportedLanguages.mode, .automatic)
        XCTAssertEqual(parakeetV3.telemetryIdentity.modelKind, .parakeetSTT)
        XCTAssertEqual(parakeetV3.telemetryIdentity.engineVariant, .fixed("v3"))

        let parakeetUnified = SpeechEngineCapabilityRegistry.capabilities(for: .parakeet(.unified))
        XCTAssertFalse(parakeetUnified.supportsTailPreview)
        XCTAssertTrue(parakeetUnified.providesWordTimestamps)
        XCTAssertTrue(parakeetUnified.supportsMeetingLivePreview)
        XCTAssertFalse(parakeetUnified.supportsCustomVocabulary)
        XCTAssertEqual(parakeetUnified.supportedLanguages, .fixed("en"))

        let whisper = SpeechEngineCapabilityRegistry.capabilities(for: .whisper(.largeV3Turbo632MB))
        XCTAssertTrue(whisper.supportsTailPreview)
        XCTAssertTrue(whisper.providesWordTimestamps)
        XCTAssertTrue(whisper.supportsMeetingLivePreview)
        XCTAssertFalse(whisper.supportsCustomVocabulary)
        XCTAssertEqual(whisper.supportedLanguages.mode, .selectable)
        XCTAssertEqual(whisper.supportedLanguages.defaultLanguage, WhisperLanguageCatalog.autoCode)
        XCTAssertEqual(whisper.supportedLanguages.supportedLanguageCodes?.first, WhisperLanguageCatalog.autoCode)
        XCTAssertEqual(whisper.modelLifecycle.variantID, WhisperModelVariant.largeV3Turbo632MB.rawValue)

        let cohere = SpeechEngineCapabilityRegistry.capabilities(for: .cohere(.march2026))
        XCTAssertFalse(cohere.supportsTailPreview)
        XCTAssertFalse(cohere.providesWordTimestamps)
        XCTAssertFalse(cohere.supportsMeetingLivePreview)
        XCTAssertFalse(cohere.supportsCustomVocabulary)
        XCTAssertEqual(cohere.supportedLanguages.mode, .selectable)
        XCTAssertEqual(cohere.modelLifecycle.minimumMemoryBytes, 16 * 1024 * 1024 * 1024)
        XCTAssertEqual(cohere.telemetryIdentity.engineVariant, .cohereComputePolicy(.march2026))
    }

    func testCohereTwoPointOhRowsAddWordTimestampsButStayBatchOnly() {
        let gib: UInt64 = 1024 * 1024 * 1024
        for variant in [CohereModelVariant.transcribe2Nano, .transcribe2] {
            let row = SpeechEngineCapabilityRegistry.capabilities(for: .cohere(variant))
            XCTAssertTrue(row.providesWordTimestamps, variant.rawValue)
            // Word timings feed final transcripts only, never live preview.
            XCTAssertFalse(row.supportsMeetingLivePreview, variant.rawValue)
            XCTAssertFalse(row.supportsTailPreview, variant.rawValue)
            XCTAssertFalse(row.supportsNativeLiveDictation, variant.rawValue)
            XCTAssertFalse(row.supportsCustomVocabulary, variant.rawValue)
            XCTAssertEqual(row.modelLifecycle.variantID, variant.rawValue)
            XCTAssertEqual(row.modelLifecycle.modelName, variant.modelName)
            XCTAssertEqual(row.telemetryIdentity.engineVariant, .cohereComputePolicy(variant))
        }
        XCTAssertEqual(
            SpeechEngineCapabilityRegistry.capabilities(for: .cohere(.transcribe2Nano))
                .modelLifecycle.minimumMemoryBytes,
            8 * gib
        )
        XCTAssertEqual(
            SpeechEngineCapabilityRegistry.capabilities(for: .cohere(.transcribe2)).modelLifecycle.minimumMemoryBytes,
            16 * gib
        )
    }

    func testCohereEngineLookupFollowsTheGivenCheckpoint() {
        XCTAssertEqual(
            SpeechEngineCapabilityRegistry.variantKey(for: .cohere, cohereModelVariant: .transcribe2Nano),
            .cohere(.transcribe2Nano)
        )
        XCTAssertEqual(
            SpeechEngineCapabilityRegistry.variantKey(for: .cohere),
            .cohere(SpeechEnginePreference.defaultCohereModelVariant)
        )
        let cohereVariants = SpeechEngineVariantKey.allCases.compactMap { key -> CohereModelVariant? in
            if case .cohere(let variant) = key { return variant }
            return nil
        }
        XCTAssertEqual(Set(cohereVariants), Set(CohereModelVariant.allCases))
    }

    func testCohereTelemetryVariantKeepsBarePolicyFor032026() {
        let suiteName = "com.macparakeet.tests.cohere-telemetry.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        CohereTranscribeEngine.ComputePolicy.gpu.save(to: defaults)

        XCTAssertEqual(SpeechEngineTelemetryVariant.cohereComputePolicy(.march2026).value(defaults: defaults), "gpu")
        XCTAssertEqual(
            SpeechEngineTelemetryVariant.cohereComputePolicy(.transcribe2Nano).value(defaults: defaults),
            "2.0-nano-gpu"
        )
        XCTAssertEqual(
            SpeechEngineTelemetryVariant.cohereComputePolicy(.transcribe2).value(defaults: defaults), "2.0-gpu"
        )
    }

    func testMemoryRequirementStatusReadsCapabilityRegistryFloor() {
        let gib: UInt64 = 1024 * 1024 * 1024

        let below = SpeechEngineCapabilityRegistry.memoryRequirementStatus(
            for: SpeechEngineVariantKey.cohere(.march2026),
            physicalMemoryBytes: 15 * gib
        )
        XCTAssertEqual(below.minimumMemoryBytes, 16 * gib)
        XCTAssertFalse(below.isSatisfied)
        XCTAssertEqual(
            below.insufficientMemoryMessage,
            "Cohere Transcribe 03-2026 needs 16 GB of memory or more — this Mac has less."
        )

        XCTAssertTrue(
            SpeechEngineCapabilityRegistry.satisfiesMemoryRequirement(
                for: SpeechEngineVariantKey.cohere(.march2026),
                physicalMemoryBytes: 16 * gib
            )
        )
        XCTAssertTrue(
            SpeechEngineCapabilityRegistry.satisfiesMemoryRequirement(
                for: SpeechEngineVariantKey.cohere(.transcribe2Nano),
                physicalMemoryBytes: 8 * gib
            )
        )
        XCTAssertFalse(
            SpeechEngineCapabilityRegistry.satisfiesMemoryRequirement(
                for: SpeechEngineVariantKey.cohere(.transcribe2),
                physicalMemoryBytes: 8 * gib
            )
        )
    }

    func testMemoryRequirementStatusLeavesEnginesWithoutFloorsUnaffected() {
        let tinyMemory: UInt64 = 1
        XCTAssertTrue(
            SpeechEngineCapabilityRegistry.satisfiesMemoryRequirement(
                for: .parakeet(.v3),
                physicalMemoryBytes: tinyMemory
            )
        )
        XCTAssertTrue(
            SpeechEngineCapabilityRegistry.satisfiesMemoryRequirement(
                for: .nemotron(.multilingual1120),
                physicalMemoryBytes: tinyMemory
            )
        )
        XCTAssertTrue(
            SpeechEngineCapabilityRegistry.satisfiesMemoryRequirement(
                for: .whisper(.largeV3Turbo632MB),
                physicalMemoryBytes: tinyMemory
            )
        )
    }

    func testRuntimeFallsBackFromPersistedCohereWhenMemoryIsBelowFloor() async {
        let runtime = STTRuntime(
            speechEngine: .cohere,
            physicalMemoryBytes: { 8 * 1024 * 1024 * 1024 }
        )

        let selection = await runtime.currentSpeechEngineSelection()
        let capabilities = await runtime.currentSpeechEngineCapabilities()

        XCTAssertEqual(selection, SpeechEngineSelection(engine: .parakeet))
        XCTAssertEqual(capabilities.key, .parakeet(.v3))
    }

    func testRuntimeRoutedCapabilitiesUseInjectedDefaults() async throws {
        let suiteName = makeIsolatedDefaultsSuite("test.routed-capabilities.")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        SpeechEnginePreference.saveParakeetModelVariant(.unified, defaults: defaults)
        let runtime = STTRuntime(
            parakeetModelVariant: SpeechEnginePreference.parakeetModelVariant(defaults: defaults),
            defaults: defaults
        )

        let capabilities = await runtime.speechEngineCapabilities(
            for: SpeechEngineSelection(engine: .parakeet)
        )

        XCTAssertEqual(capabilities.key, .parakeet(.unified))
    }

    func testNemotronReadinessLanguageMatchesNormalizedLoadedLanguage() {
        XCTAssertTrue(
            STTRuntime.nemotronLanguageMatchesLoadedEngine(
                requested: "en_US",
                loaded: "en-US"
            )
        )
        XCTAssertFalse(
            STTRuntime.nemotronLanguageMatchesLoadedEngine(
                requested: "fr",
                loaded: "en-US"
            )
        )
    }

    func testRuntimeRejectsExplicitCohereSwitchWhenMemoryIsBelowFloor() async {
        let runtime = STTRuntime(physicalMemoryBytes: { 8 * 1024 * 1024 * 1024 })

        do {
            try await runtime.setSpeechEngine(.cohere)
            XCTFail("Expected Cohere switch to fail below the memory floor")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("16 GB"), error.localizedDescription)
        }
    }

    func testWhisperVariantSetIsClosed() {
        XCTAssertEqual(WhisperModelVariant.allCases, [.largeV3Turbo632MB])
        XCTAssertEqual(
            WhisperModelVariant.normalize("whisper-large-v3-v20240930-turbo-632MB"),
            .largeV3Turbo632MB
        )
        XCTAssertNil(WhisperModelVariant.normalize("whisper-small"))
    }
}
