import XCTest
@testable import MacParakeetCore
@testable import MacParakeetViewModels

@MainActor
final class EngineSettingsViewModelTests: XCTestCase {
    private var defaults: UserDefaults!
    private var defaultsSuiteName: String!

    override func setUp() {
        defaultsSuiteName = makeIsolatedDefaultsSuite("test.enginesettings.")
        defaults = UserDefaults(suiteName: defaultsSuiteName)!
        defaults.removePersistentDomain(forName: defaultsSuiteName)
    }

    override func tearDown() {
        Telemetry.configure(NoOpTelemetryService())
        defaults = nil
        defaultsSuiteName = nil
    }

    private func makeViewModel(
        parakeetCached: @escaping @Sendable (ParakeetModelVariant) -> Bool = { _ in false },
        nemotronCached: @escaping @Sendable (NemotronModelVariant, String?) -> Bool = { _, _ in false },
        cohereCached: @escaping @Sendable () -> Bool = { false },
        // Per-checkpoint override; when nil every checkpoint reads `cohereCached`.
        cohereVariantCached: (@Sendable (CohereModelVariant) -> Bool)? = nil,
        cohereCacheDirectoryExists: @escaping @Sendable () -> Bool = { false },
        deleteParakeet: @escaping @Sendable (ParakeetModelVariant) -> Bool = { _ in false },
        deleteNemotron: @escaping @Sendable (NemotronModelVariant, String?) -> Bool = { _, _ in false },
        deleteWhisper: @escaping @Sendable (String) -> Bool = { _ in false },
        deleteCohere: @escaping @Sendable () -> Bool = { false },
        deleteCohereVariant: (@Sendable (CohereModelVariant) -> Bool)? = nil,
        // Default well above the Cohere gate so non-memory tests are unaffected
        // by the host's actual RAM (CI runners can be < 16 GB).
        physicalMemoryBytes: @escaping @Sendable () -> UInt64 = { 32 * 1024 * 1024 * 1024 }
    ) -> EngineSettingsViewModel {
        EngineSettingsViewModel(
            defaults: defaults,
            parakeetModelVariantCached: parakeetCached,
            nemotronModelVariantCached: nemotronCached,
            cohereModelCached: cohereVariantCached ?? { _ in cohereCached() },
            cohereModelCacheDirectoryExists: { _ in cohereCacheDirectoryExists() },
            deleteParakeetModelOnDisk: deleteParakeet,
            deleteNemotronModelOnDisk: deleteNemotron,
            deleteWhisperModelOnDisk: deleteWhisper,
            deleteCohereModelOnDisk: deleteCohereVariant ?? { _ in deleteCohere() },
            physicalMemoryBytes: physicalMemoryBytes
        )
    }

    private func waitUntil(
        timeout: Duration = .seconds(1),
        pollInterval: Duration = .milliseconds(10),
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while !condition() {
            if clock.now >= deadline {
                XCTFail("Timed out waiting for condition", file: file, line: line)
                return
            }
            try await Task.sleep(for: pollInterval)
        }
    }

    private func waitForModelStatusRefreshToFinish(
        _ vm: EngineSettingsViewModel,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        try await waitUntil(file: file, line: line) {
            vm.nemotronModelStatus != .checking && vm.whisperModelStatus != .checking
                && vm.cohereModelStatus != .checking
        }
    }

    func testSelectionDefaultsReadFromSpeechEnginePreferenceHelpers() {
        let vm = makeViewModel()

        XCTAssertEqual(vm.speechEnginePreference, SpeechEnginePreference.current(defaults: defaults))
        XCTAssertEqual(
            vm.transcriptionSpeechEnginePreference,
            SpeechEnginePreference.transcription(defaults: defaults)
        )
        XCTAssertFalse(vm.usesDifferentFinalTranscriptionEngine)
        XCTAssertNil(defaults.string(forKey: SpeechEnginePreference.transcriptionDefaultsKey))
        XCTAssertEqual(vm.parakeetModelVariant, SpeechEnginePreference.parakeetModelVariant(defaults: defaults))
        XCTAssertEqual(vm.nemotronModelVariant, SpeechEnginePreference.nemotronModelVariant(defaults: defaults))
        XCTAssertEqual(
            vm.whisperDefaultLanguage, SpeechEnginePreference.whisperDefaultLanguage(defaults: defaults) ?? "auto")
        XCTAssertEqual(vm.whisperDefaultLanguage, "auto")
        XCTAssertEqual(vm.cohereComputePolicy, CohereTranscribeEngine.ComputePolicy.current(defaults: defaults))
        XCTAssertEqual(vm.cohereComputePolicy, .ane)
    }

    func testTranscriptionEngineSelectionPersistsWithoutChangingDictationEngine() {
        SpeechEnginePreference.whisper.save(to: defaults)
        let vm = makeViewModel()

        XCTAssertEqual(vm.transcriptionSpeechEnginePreference, .whisper)
        XCTAssertTrue(vm.selectTranscriptionSpeechEngine(.parakeet))
        XCTAssertTrue(vm.usesDifferentFinalTranscriptionEngine)

        let reloaded = makeViewModel()
        XCTAssertEqual(reloaded.speechEnginePreference, .whisper)
        XCTAssertEqual(reloaded.transcriptionSpeechEnginePreference, .parakeet)
        XCTAssertEqual(SpeechEnginePreference.current(defaults: defaults), .whisper)
        XCTAssertEqual(SpeechEnginePreference.transcription(defaults: defaults), .parakeet)
    }

    func testRecordingsEngineSelectionMapsNilToInheritedLiveEngine() {
        let vm = makeViewModel()
        vm.whisperModelStatus = .notLoaded

        XCTAssertNil(vm.recordingsSpeechEngineSelection)

        vm.recordingsSpeechEngineSelection = .whisper

        XCTAssertEqual(vm.recordingsSpeechEngineSelection, .whisper)
        XCTAssertTrue(vm.usesDifferentFinalTranscriptionEngine)
        XCTAssertEqual(vm.transcriptionSpeechEnginePreference, .whisper)
        XCTAssertEqual(SpeechEnginePreference.transcription(defaults: defaults), .whisper)
    }

    func testSelectingLiveEngineForRecordingsCollapsesToSameEngine() {
        SpeechEnginePreference.saveFinalTranscriptionOverride(.whisper, defaults: defaults)
        let vm = makeViewModel()

        XCTAssertEqual(vm.recordingsSpeechEngineSelection, .whisper)

        vm.recordingsSpeechEngineSelection = .parakeet

        XCTAssertNil(vm.recordingsSpeechEngineSelection)
        XCTAssertFalse(vm.usesDifferentFinalTranscriptionEngine)
        XCTAssertEqual(vm.transcriptionSpeechEnginePreference, .parakeet)
        XCTAssertNil(defaults.string(forKey: SpeechEnginePreference.transcriptionDefaultsKey))
    }

    func testRecordingsSelectionPreservesExplicitEqualValuedOverride() {
        SpeechEnginePreference.saveFinalTranscriptionOverride(.parakeet, defaults: defaults)
        let vm = makeViewModel()

        XCTAssertEqual(vm.recordingsSpeechEngineSelection, .parakeet)
        XCTAssertTrue(vm.usesDifferentFinalTranscriptionEngine)
        XCTAssertEqual(
            defaults.string(forKey: SpeechEnginePreference.transcriptionDefaultsKey),
            SpeechEnginePreference.parakeet.rawValue
        )
    }

    func testSelectingSameEngineClearsRecordingsOverride() {
        SpeechEnginePreference.saveFinalTranscriptionOverride(.whisper, defaults: defaults)
        let vm = makeViewModel()

        vm.recordingsSpeechEngineSelection = nil

        XCTAssertNil(vm.recordingsSpeechEngineSelection)
        XCTAssertFalse(vm.usesDifferentFinalTranscriptionEngine)
        XCTAssertEqual(vm.transcriptionSpeechEnginePreference, .parakeet)
        XCTAssertNil(defaults.string(forKey: SpeechEnginePreference.transcriptionDefaultsKey))
    }

    func testChangingLiveEngineAlsoMovesInheritedFinalRoute() {
        let vm = makeViewModel()
        vm.whisperModelStatus = .notLoaded

        vm.speechEnginePreference = .whisper

        XCTAssertEqual(SpeechEnginePreference.current(defaults: defaults), .whisper)
        XCTAssertEqual(SpeechEnginePreference.finalTranscription(defaults: defaults), .whisper)
        XCTAssertEqual(vm.transcriptionSpeechEnginePreference, .whisper)
        XCTAssertFalse(vm.usesDifferentFinalTranscriptionEngine)
        XCTAssertNil(defaults.string(forKey: SpeechEnginePreference.transcriptionDefaultsKey))
    }

    func testSuccessfulLiveEngineChangeClearsFailedRecordingsSelectionError() {
        let vm = makeViewModel()

        XCTAssertFalse(vm.selectTranscriptionSpeechEngine(.whisper))
        XCTAssertNotNil(vm.transcriptionSpeechEngineError)

        vm.whisperModelStatus = .notLoaded
        vm.speechEnginePreference = .whisper

        XCTAssertNil(vm.transcriptionSpeechEngineError)
    }

    func testRejectedLiveEngineChangePreservesFailedRecordingsSelectionError() {
        let vm = makeViewModel()

        XCTAssertFalse(vm.selectTranscriptionSpeechEngine(.whisper))
        let recordingsError = vm.transcriptionSpeechEngineError

        vm.speechEnginePreference = .nemotron

        XCTAssertEqual(vm.speechEnginePreference, .parakeet)
        XCTAssertEqual(vm.transcriptionSpeechEngineError, recordingsError)
    }

    func testFailedLiveEngineChangePreservesFailedRecordingsSelectionError() async throws {
        let stt = MockSTTClient()
        await stt.configureSpeechEngineSwitch(error: STTError.engineBusy)
        let vm = makeViewModel()
        vm.configure(sttClient: stt, speechEngineSwitcher: stt)

        XCTAssertFalse(vm.selectTranscriptionSpeechEngine(.whisper))
        let recordingsError = vm.transcriptionSpeechEngineError

        vm.whisperModelStatus = .notLoaded
        vm.speechEnginePreference = .whisper

        try await waitUntil { !vm.speechEngineSwitching }
        XCTAssertEqual(vm.speechEnginePreference, .parakeet)
        XCTAssertEqual(vm.transcriptionSpeechEngineError, recordingsError)
    }

    func testEnablingFinalOverridePersistsEvenWhenItMatchesLiveEngine() {
        let vm = makeViewModel()

        vm.setUsesDifferentFinalTranscriptionEngine(true)

        XCTAssertTrue(vm.usesDifferentFinalTranscriptionEngine)
        XCTAssertEqual(vm.transcriptionSpeechEnginePreference, .parakeet)
        XCTAssertEqual(
            defaults.string(forKey: SpeechEnginePreference.transcriptionDefaultsKey),
            SpeechEnginePreference.parakeet.rawValue
        )
    }

    func testDisablingFinalOverrideClearsKeyAndRestoresLiveInheritance() {
        SpeechEnginePreference.whisper.save(to: defaults)
        SpeechEnginePreference.saveFinalTranscriptionOverride(.parakeet, defaults: defaults)
        let vm = makeViewModel()

        vm.setUsesDifferentFinalTranscriptionEngine(false)

        XCTAssertFalse(vm.usesDifferentFinalTranscriptionEngine)
        XCTAssertEqual(vm.transcriptionSpeechEnginePreference, .whisper)
        XCTAssertEqual(SpeechEnginePreference.finalTranscription(defaults: defaults), .whisper)
        XCTAssertNil(defaults.string(forKey: SpeechEnginePreference.transcriptionDefaultsKey))
    }

    func testExplicitFinalOverrideDoesNotMoveWithLiveEngine() {
        SpeechEnginePreference.saveFinalTranscriptionOverride(.parakeet, defaults: defaults)
        let vm = makeViewModel()
        vm.whisperModelStatus = .notLoaded

        vm.speechEnginePreference = .whisper

        XCTAssertTrue(vm.usesDifferentFinalTranscriptionEngine)
        XCTAssertEqual(vm.transcriptionSpeechEnginePreference, .parakeet)
        XCTAssertEqual(SpeechEnginePreference.finalTranscription(defaults: defaults), .parakeet)
    }

    func testFailedLiveSwitchResyncsFinalRouteWhenOverrideWasDisabledDuringSwitch() async throws {
        SpeechEnginePreference.saveFinalTranscriptionOverride(.parakeet, defaults: defaults)
        let stt = MockSTTClient()
        await stt.configureSpeechEngineSwitch(error: STTError.engineBusy)
        let vm = makeViewModel()
        vm.configure(sttClient: stt, speechEngineSwitcher: stt)
        vm.whisperModelStatus = .notLoaded

        vm.speechEnginePreference = .whisper
        vm.setUsesDifferentFinalTranscriptionEngine(false)

        try await waitUntil { !vm.speechEngineSwitching }
        XCTAssertEqual(vm.speechEnginePreference, .parakeet)
        XCTAssertFalse(vm.usesDifferentFinalTranscriptionEngine)
        XCTAssertEqual(vm.transcriptionSpeechEnginePreference, .parakeet)
        XCTAssertEqual(SpeechEnginePreference.finalTranscription(defaults: defaults), .parakeet)
    }

    func testTranscriptionSelectionCountsAsEngineUsage() {
        SpeechEnginePreference.cohere.saveForTranscriptions(to: defaults)
        let vm = makeViewModel()

        XCTAssertTrue(vm.usesSpeechEngine(.cohere))
        XCTAssertTrue(vm.usesSpeechEngine(.parakeet))
        XCTAssertFalse(vm.usesSpeechEngine(.whisper))
    }

    func testDeleteCohereModelIsBlockedWhenUsedForTranscriptions() async {
        SpeechEnginePreference.cohere.saveForTranscriptions(to: defaults)
        let recorder = CohereDeleteRecorder()
        let vm = makeViewModel(
            cohereCached: { recorder.isCached },
            deleteCohere: {
                recorder.delete()
                return true
            }
        )
        vm.cohereModelStatus = .notLoaded

        vm.deleteCohereModel()
        await Task.yield()

        XCTAssertEqual(recorder.deleteCount, 0)
        XCTAssertEqual(vm.cohereModelStatus, .notLoaded)
    }

    func testDeleteCohereModelIsBlockedWhileMeetingOwnsCapturedRoutes() async {
        let recorder = CohereDeleteRecorder()
        let vm = makeViewModel(
            cohereCached: { recorder.isCached },
            deleteCohere: {
                recorder.delete()
                return true
            }
        )
        vm.cohereModelStatus = .notLoaded
        vm.speechEngineSwitchAvailability = .meetingActive

        vm.deleteCohereModel()
        await Task.yield()

        XCTAssertEqual(recorder.deleteCount, 0)
        XCTAssertEqual(vm.cohereModelStatus, .notLoaded)
    }

    func testSetSpeechEnginePreferencePersistsWhenTargetModelIsMarkedDownloaded() {
        let vm = makeViewModel()
        vm.whisperModelStatus = .notLoaded

        vm.speechEnginePreference = .whisper

        let reloaded = makeViewModel()
        XCTAssertEqual(reloaded.speechEnginePreference, .whisper)
        XCTAssertEqual(SpeechEnginePreference.current(defaults: defaults), .whisper)
        XCTAssertNil(vm.speechEngineError)
    }

    func testSetParakeetModelVariantPersists() {
        let vm = makeViewModel()

        vm.parakeetModelVariant = .v2

        let reloaded = makeViewModel()
        XCTAssertEqual(reloaded.parakeetModelVariant, .v2)
        XCTAssertEqual(SpeechEnginePreference.parakeetModelVariant(defaults: defaults), .v2)
    }

    func testSetNemotronModelVariantPersists() {
        let vm = makeViewModel()

        vm.nemotronModelVariant = .english1120

        let reloaded = makeViewModel()
        XCTAssertEqual(reloaded.nemotronModelVariant, .english1120)
        XCTAssertEqual(SpeechEnginePreference.nemotronModelVariant(defaults: defaults), .english1120)
    }

    func testSetWhisperDefaultLanguagePersistsNormalizedValue() {
        let vm = makeViewModel()

        vm.whisperDefaultLanguage = "KO_kr"

        let reloaded = makeViewModel()
        XCTAssertEqual(reloaded.whisperDefaultLanguage, "ko")
        XCTAssertEqual(SpeechEnginePreference.whisperDefaultLanguage(defaults: defaults), "ko")
    }

    func testSetCohereComputePolicyPersists() {
        let vm = makeViewModel()
        XCTAssertEqual(vm.cohereComputePolicy, .ane)

        vm.cohereComputePolicy = .gpu

        let reloaded = makeViewModel()
        XCTAssertEqual(reloaded.cohereComputePolicy, .gpu)
        XCTAssertEqual(CohereTranscribeEngine.ComputePolicy.current(defaults: defaults), .gpu)
    }

    func testCohereComputePolicyNeedsRelaunchTracksDivergenceFromLaunchValue() {
        let vm = makeViewModel()
        XCTAssertFalse(vm.cohereComputePolicyNeedsRelaunch)

        vm.cohereComputePolicy = .gpu
        XCTAssertTrue(vm.cohereComputePolicyNeedsRelaunch)

        // Flipping back to the launch value clears the pending state — the
        // running engine already matches, so no relaunch is needed.
        vm.cohereComputePolicy = .ane
        XCTAssertFalse(vm.cohereComputePolicyNeedsRelaunch)
    }

    func testRequestConfirmationSetsPendingAndClearsExistingError() {
        let vm = makeViewModel()
        vm.speechEngineError = "previous error"

        vm.requestSpeechEngineSwitchConfirmation(to: .whisper)

        XCTAssertEqual(vm.pendingSpeechEngineSwitchConfirmation, .whisper)
        XCTAssertNil(vm.speechEngineError)
    }

    func testRequestConfirmationIgnoresCurrentEngine() {
        let vm = makeViewModel()

        vm.requestSpeechEngineSwitchConfirmation(to: .parakeet)

        XCTAssertNil(vm.pendingSpeechEngineSwitchConfirmation)
    }

    func testCancelPendingConfirmationClearsPending() {
        let vm = makeViewModel()
        vm.requestSpeechEngineSwitchConfirmation(to: .whisper)

        vm.cancelPendingSpeechEngineSwitchConfirmation()

        XCTAssertNil(vm.pendingSpeechEngineSwitchConfirmation)
    }

    func testConfirmPendingSwitchClearsPendingAndPersistsWhenTargetModelIsMarkedDownloaded() {
        let vm = makeViewModel()
        vm.whisperModelStatus = .notLoaded
        vm.requestSpeechEngineSwitchConfirmation(to: .whisper)

        vm.confirmPendingSpeechEngineSwitch()

        XCTAssertNil(vm.pendingSpeechEngineSwitchConfirmation)
        XCTAssertEqual(vm.speechEnginePreference, .whisper)
        XCTAssertEqual(SpeechEnginePreference.current(defaults: defaults), .whisper)
        XCTAssertNil(vm.speechEngineError)
        XCTAssertFalse(vm.speechEngineSwitching)
        XCTAssertNil(vm.speechEngineSwitchTarget)
    }

    func testConfirmPendingSwitchClearsPendingAndRestoresCurrentEngineWhenTargetModelIsMissing() {
        let vm = makeViewModel()
        vm.requestSpeechEngineSwitchConfirmation(to: .whisper)

        vm.confirmPendingSpeechEngineSwitch()

        XCTAssertNil(vm.pendingSpeechEngineSwitchConfirmation)
        XCTAssertEqual(vm.speechEnginePreference, .parakeet)
        XCTAssertEqual(SpeechEnginePreference.current(defaults: defaults), .parakeet)
        XCTAssertEqual(vm.speechEngineError, "Download the Whisper model before switching engines.")
        XCTAssertFalse(vm.speechEngineSwitching)
        XCTAssertNil(vm.speechEngineSwitchTarget)
    }

    func testConfirmPendingSwitchClearsPendingAndPersistsWhenCohereIsMarkedDownloaded() {
        let vm = makeViewModel()
        vm.cohereModelStatus = .notLoaded
        vm.requestSpeechEngineSwitchConfirmation(to: .cohere)

        vm.confirmPendingSpeechEngineSwitch()

        XCTAssertNil(vm.pendingSpeechEngineSwitchConfirmation)
        XCTAssertEqual(vm.speechEnginePreference, .cohere)
        XCTAssertEqual(SpeechEnginePreference.current(defaults: defaults), .cohere)
        XCTAssertNil(vm.speechEngineError)
        XCTAssertFalse(vm.speechEngineSwitching)
        XCTAssertNil(vm.speechEngineSwitchTarget)
    }

    func testConfirmPendingSwitchAllowsCohereWhileModelStatusCheckIsInFlight() {
        let vm = makeViewModel(cohereCached: { true })
        vm.cohereModelStatus = .checking
        vm.requestSpeechEngineSwitchConfirmation(to: .cohere)

        vm.confirmPendingSpeechEngineSwitch()

        XCTAssertNil(vm.pendingSpeechEngineSwitchConfirmation)
        XCTAssertEqual(vm.speechEnginePreference, .cohere)
        XCTAssertEqual(SpeechEnginePreference.current(defaults: defaults), .cohere)
        XCTAssertNil(vm.speechEngineError)
    }

    func testConfirmPendingSwitchBlocksCohereWhileModelDeleteIsInFlight() {
        let vm = makeViewModel(cohereCached: { true })
        vm.cohereModelStatus = .notLoaded
        vm.cohereDeleting = true
        vm.requestSpeechEngineSwitchConfirmation(to: .cohere)

        vm.confirmPendingSpeechEngineSwitch()

        XCTAssertNil(vm.pendingSpeechEngineSwitchConfirmation)
        XCTAssertEqual(vm.speechEnginePreference, .parakeet)
        XCTAssertEqual(SpeechEnginePreference.current(defaults: defaults), .parakeet)
        XCTAssertEqual(vm.speechEngineError, "Finish deleting Cohere Transcribe 03-2026 before switching engines.")
    }

    func testConfirmPendingSwitchBlocksCohereWhileModelStatusCheckIsInFlightAndCacheMissing() {
        let vm = makeViewModel(cohereCached: { false })
        vm.cohereModelStatus = .checking
        vm.requestSpeechEngineSwitchConfirmation(to: .cohere)

        vm.confirmPendingSpeechEngineSwitch()

        XCTAssertNil(vm.pendingSpeechEngineSwitchConfirmation)
        XCTAssertEqual(vm.speechEnginePreference, .parakeet)
        XCTAssertEqual(SpeechEnginePreference.current(defaults: defaults), .parakeet)
        XCTAssertEqual(vm.speechEngineError, "Download Cohere Transcribe 03-2026 before switching engines.")
    }

    func testConfirmPendingSwitchClearsPendingAndRestoresCurrentEngineWhenCohereModelIsMissing() {
        let vm = makeViewModel()
        vm.cohereModelStatus = .notDownloaded
        vm.requestSpeechEngineSwitchConfirmation(to: .cohere)

        vm.confirmPendingSpeechEngineSwitch()

        XCTAssertNil(vm.pendingSpeechEngineSwitchConfirmation)
        XCTAssertEqual(vm.speechEnginePreference, .parakeet)
        XCTAssertEqual(SpeechEnginePreference.current(defaults: defaults), .parakeet)
        XCTAssertEqual(vm.speechEngineError, "Download Cohere Transcribe 03-2026 before switching engines.")
        XCTAssertFalse(vm.speechEngineSwitching)
        XCTAssertNil(vm.speechEngineSwitchTarget)
    }

    // MARK: - Cohere checkpoint

    private let gib: UInt64 = 1024 * 1024 * 1024

    private func persistedCohereVariant() -> CohereModelVariant {
        SpeechEnginePreference.cohereModelVariant(defaults: defaults, physicalMemoryBytes: 32 * gib)
    }

    func testFreshLowMemoryMacStartsOnNanoAndMeetsItsFloor() {
        let vm = makeViewModel(physicalMemoryBytes: { 8 * self.gib })
        XCTAssertEqual(vm.cohereModelVariant, .transcribe2Nano)
        XCTAssertTrue(vm.cohereMeetsMemoryRequirement)
        XCTAssertFalse(vm.cohereMeetsMemoryRequirement(for: .march2026))
        XCTAssertFalse(vm.cohereMeetsMemoryRequirement(for: .transcribe2))
    }

    func testCohereVariantChangeWhileUnusedSavesWithoutABanner() async throws {
        let client = MockSTTClient()
        let vm = makeViewModel()
        vm.configure(speechEngineSwitcher: client)
        XCTAssertEqual(vm.cohereModelVariant, .march2026)

        // Not downloaded is fine: nothing loads it until Cohere is used.
        vm.cohereModelVariant = .transcribe2Nano
        XCTAssertFalse(vm.speechEngineSwitching)

        try await waitUntil { self.persistedCohereVariant() == .transcribe2Nano }
        let switches = await client.cohereModelVariantSwitches
        XCTAssertEqual(switches, [.transcribe2Nano])
        XCTAssertFalse(vm.isCohereVariantSwitch)
        XCTAssertNil(vm.speechEngineError)
    }

    func testCohereVariantChangeWhileInUseRequiresTheDownload() async throws {
        SpeechEnginePreference.cohere.save(to: defaults)
        let client = MockSTTClient()
        let vm = makeViewModel(cohereVariantCached: { $0 == .march2026 })
        vm.configure(speechEngineSwitcher: client)
        vm.downloadedCohereVariants = [.march2026]

        vm.cohereModelVariant = .transcribe2

        XCTAssertEqual(vm.cohereModelVariant, .march2026)
        XCTAssertEqual(vm.speechEngineError, "Download Cohere Transcribe 2.0 before switching to it.")
        XCTAssertFalse(vm.speechEngineSwitching)
        XCTAssertEqual(persistedCohereVariant(), .march2026)
        let switches = await client.cohereModelVariantSwitches
        XCTAssertTrue(switches.isEmpty)
    }

    func testCohereVariantChangeWhileInUseIsGatedOnTheTargetMemoryFloor() async throws {
        SpeechEnginePreference.cohere.save(to: defaults)
        SpeechEnginePreference.saveCohereModelVariant(.transcribe2Nano, defaults: defaults)
        let client = MockSTTClient()
        let vm = makeViewModel(cohereCached: { true }, physicalMemoryBytes: { 8 * self.gib })
        vm.configure(speechEngineSwitcher: client)
        vm.downloadedCohereVariants = Set(CohereModelVariant.allCases)

        vm.cohereModelVariant = .transcribe2

        XCTAssertEqual(vm.cohereModelVariant, .transcribe2Nano)
        XCTAssertEqual(vm.speechEngineError, EngineSettingsViewModel.cohereInsufficientMemoryMessage(for: .transcribe2))
        let switches = await client.cohereModelVariantSwitches
        XCTAssertTrue(switches.isEmpty)
    }

    func testCohereVariantChangeWhileInUseReloadsThenPersists() async throws {
        SpeechEnginePreference.cohere.save(to: defaults)
        let client = MockSTTClient()
        let vm = makeViewModel(cohereCached: { true })
        vm.configure(speechEngineSwitcher: client)
        vm.downloadedCohereVariants = [.march2026, .transcribe2Nano]

        vm.cohereModelVariant = .transcribe2Nano
        XCTAssertTrue(vm.speechEngineSwitching)
        XCTAssertTrue(vm.isCohereVariantSwitch)
        XCTAssertEqual(vm.speechEngineSwitchTarget, .cohere)

        try await waitUntil { !vm.speechEngineSwitching }
        let switches = await client.cohereModelVariantSwitches
        XCTAssertEqual(switches, [.transcribe2Nano])
        XCTAssertEqual(persistedCohereVariant(), .transcribe2Nano)
        XCTAssertFalse(vm.isCohereVariantSwitch)
        XCTAssertNil(vm.speechEngineError)
    }

    func testCohereVariantChangeRevertsWhenTheRuntimeFails() async throws {
        SpeechEnginePreference.cohere.save(to: defaults)
        let client = MockSTTClient()
        await client.setCohereModelVariantSwitchError(STTError.engineBusy)
        let vm = makeViewModel(cohereCached: { true })
        vm.configure(speechEngineSwitcher: client)
        vm.downloadedCohereVariants = Set(CohereModelVariant.allCases)

        vm.cohereModelVariant = .transcribe2Nano
        try await waitUntil { !vm.speechEngineSwitching }

        XCTAssertEqual(vm.cohereModelVariant, .march2026)
        XCTAssertEqual(persistedCohereVariant(), .march2026)
        XCTAssertEqual(vm.speechEngineError, STTError.engineBusy.localizedDescription)
    }

    func testDeleteCohereVariantRemovesOtherCheckpointsButProtectsTheInUseOne() async throws {
        SpeechEnginePreference.cohere.save(to: defaults)
        let recorder = CohereVariantDeleteRecorder()
        let vm = makeViewModel(
            cohereCached: { true },
            deleteCohereVariant: { recorder.record($0) }
        )
        vm.downloadedCohereVariants = [.march2026, .transcribe2Nano]
        vm.cohereModelStatus = .notLoaded

        vm.deleteCohereVariant(.march2026)
        XCTAssertFalse(vm.cohereDeleting)

        vm.deleteCohereVariant(.transcribe2Nano)
        XCTAssertTrue(vm.cohereDeleting)
        XCTAssertFalse(vm.downloadedCohereVariants.contains(.transcribe2Nano))
        // The selected checkpoint's row is untouched by another's delete.
        XCTAssertEqual(vm.cohereModelStatus, .notLoaded)

        try await waitUntil { !vm.cohereDeleting }
        XCTAssertEqual(recorder.deleted, [.transcribe2Nano])
    }

    func testDownloadCohereVariantIsGatedOnThatCheckpointsMemoryFloor() {
        let vm = makeViewModel(physicalMemoryBytes: { 8 * self.gib })
        XCTAssertEqual(vm.cohereModelVariant, .transcribe2Nano)

        vm.downloadCohereModel(variant: .transcribe2)

        XCTAssertFalse(vm.cohereDownloading)
        XCTAssertNil(vm.cohereDownloadingVariant)
        XCTAssertEqual(vm.speechEngineError, EngineSettingsViewModel.cohereInsufficientMemoryMessage(for: .transcribe2))
    }

    func testCohereStatusDetailNamesTheSelectedCheckpoint() async throws {
        SpeechEnginePreference.saveCohereModelVariant(.transcribe2Nano, defaults: defaults)
        let vm = makeViewModel(cohereVariantCached: { $0 == .transcribe2Nano })

        vm.refreshModelStatus()
        try await waitForModelStatusRefreshToFinish(vm)

        XCTAssertEqual(vm.downloadedCohereVariants, [.transcribe2Nano])
        XCTAssertEqual(vm.cohereModelStatus, .notLoaded)
        XCTAssertEqual(
            vm.cohereModelStatusDetail,
            "Cohere Transcribe 2.0 Nano · Installed locally, loads when selected."
        )
    }

    // MARK: - Cohere memory gate

    func testCohereMemoryThresholdMatchesCapabilityRegistry() throws {
        let registryMinimumMemoryBytes = try XCTUnwrap(
            SpeechEngineCapabilityRegistry.capabilities(for: SpeechEngineVariantKey.cohere(.march2026))
                .modelLifecycle.minimumMemoryBytes
        )
        XCTAssertEqual(
            EngineSettingsViewModel.cohereMinimumMemoryBytes,
            registryMinimumMemoryBytes
        )
    }

    func testCohereMeetsMemoryRequirementReflectsInstalledMemory() {
        let gib: UInt64 = 1024 * 1024 * 1024
        SpeechEnginePreference.saveCohereModelVariant(.march2026, defaults: defaults)
        XCTAssertFalse(makeViewModel(physicalMemoryBytes: { 8 * gib }).cohereMeetsMemoryRequirement)
        XCTAssertFalse(makeViewModel(physicalMemoryBytes: { 15 * gib }).cohereMeetsMemoryRequirement)
        XCTAssertTrue(makeViewModel(physicalMemoryBytes: { 16 * gib }).cohereMeetsMemoryRequirement)
        XCTAssertTrue(makeViewModel(physicalMemoryBytes: { 32 * gib }).cohereMeetsMemoryRequirement)
    }

    func testDownloadCohereModelIsBlockedBelowMemoryThreshold() {
        SpeechEnginePreference.saveCohereModelVariant(.march2026, defaults: defaults)
        let vm = makeViewModel(physicalMemoryBytes: { 8 * 1024 * 1024 * 1024 })
        vm.downloadCohereModel()
        XCTAssertFalse(vm.cohereDownloading)
        XCTAssertEqual(vm.speechEngineError, EngineSettingsViewModel.cohereInsufficientMemoryMessage)
    }

    func testConfirmPendingSwitchBlocksCohereBelowMemoryThreshold() {
        // Model is present, so only the memory gate can block the switch.
        SpeechEnginePreference.saveCohereModelVariant(.march2026, defaults: defaults)
        let vm = makeViewModel(cohereCached: { true }, physicalMemoryBytes: { 8 * 1024 * 1024 * 1024 })
        vm.cohereModelStatus = .notLoaded
        vm.requestSpeechEngineSwitchConfirmation(to: .cohere)

        vm.confirmPendingSpeechEngineSwitch()

        XCTAssertNil(vm.pendingSpeechEngineSwitchConfirmation)
        XCTAssertEqual(vm.speechEnginePreference, .parakeet)
        XCTAssertEqual(SpeechEnginePreference.current(defaults: defaults), .parakeet)
        XCTAssertEqual(vm.speechEngineError, EngineSettingsViewModel.cohereInsufficientMemoryMessage)
    }

    func testConfirmPendingSwitchAllowsCohereAtMemoryThreshold() {
        let vm = makeViewModel(cohereCached: { true }, physicalMemoryBytes: { 16 * 1024 * 1024 * 1024 })
        vm.cohereModelStatus = .notLoaded
        vm.requestSpeechEngineSwitchConfirmation(to: .cohere)

        vm.confirmPendingSpeechEngineSwitch()

        XCTAssertEqual(vm.speechEnginePreference, .cohere)
        XCTAssertEqual(SpeechEnginePreference.current(defaults: defaults), .cohere)
    }

    func testSwitchUnavailableMessageReturnsNilWhenAvailable() {
        XCTAssertNil(EngineSettingsViewModel.speechEngineSwitchUnavailableMessage(for: .available))
    }

    func testSwitchUnavailableMessagePinsCurrentCopyForUnavailableStates() {
        let cases: [(SpeechEngineSwitchAvailability, String)] = [
            (.meetingActive, "Stop the meeting recording to switch engines"),
            (.transcribing, "Finishing transcription — switch when it completes"),
            (.switchInProgress, "Finishing engine switch — try again in a moment"),
            (.unavailable, "Speech engine is temporarily unavailable"),
        ]

        for (availability, message) in cases {
            XCTAssertEqual(
                EngineSettingsViewModel.speechEngineSwitchUnavailableMessage(for: availability),
                message
            )
        }
    }

    func testInstanceSwitchUnavailableMessageReflectsStoredAvailability() {
        let vm = makeViewModel()

        vm.speechEngineSwitchAvailability = .switchInProgress

        XCTAssertEqual(
            vm.speechEngineSwitchUnavailableMessage,
            "Finishing engine switch — try again in a moment"
        )
    }

    func testDownloadedParakeetVariantsReflectsTrueCachedStub() async throws {
        let vm = makeViewModel(parakeetCached: { _ in true })

        vm.refreshModelStatus()

        try await waitUntil { vm.downloadedParakeetVariants == Set(ParakeetModelVariant.allCases) }
        XCTAssertEqual(vm.downloadedParakeetVariants, Set(ParakeetModelVariant.allCases))
        XCTAssertEqual(vm.parakeetStatus, .unknown)
        XCTAssertEqual(vm.parakeetStatusDetail, "Unavailable in this runtime.")
    }

    func testDownloadedParakeetVariantsReflectsFalseCachedStub() async throws {
        let vm = makeViewModel(parakeetCached: { _ in false })

        vm.refreshModelStatus()

        try await waitForModelStatusRefreshToFinish(vm)
        XCTAssertTrue(vm.downloadedParakeetVariants.isEmpty)
        XCTAssertEqual(vm.parakeetStatus, .unknown)
        XCTAssertEqual(vm.parakeetStatusDetail, "Unavailable in this runtime.")
    }

    func testDownloadedNemotronVariantsReflectsTrueCachedStubAndMarksSelectedVariantAvailable() async throws {
        let vm = makeViewModel(nemotronCached: { _, _ in true })

        vm.refreshModelStatus()

        try await waitUntil { vm.downloadedNemotronVariants == Set(NemotronModelVariant.allCases) }
        XCTAssertEqual(vm.downloadedNemotronVariants, Set(NemotronModelVariant.allCases))
        XCTAssertTrue(vm.isNemotronModelAvailable)
        XCTAssertEqual(vm.nemotronModelStatus, .notLoaded)
        XCTAssertEqual(
            vm.nemotronModelStatusDetail,
            "Nemotron 3.5 ASR Streaming 0.6B · Installed locally, loads when selected."
        )
    }

    func testDownloadedNemotronVariantsReflectsFalseCachedStubAndMarksSelectedVariantUnavailable() async throws {
        let vm = makeViewModel(nemotronCached: { _, _ in false })

        vm.refreshModelStatus()

        try await waitForModelStatusRefreshToFinish(vm)
        XCTAssertTrue(vm.downloadedNemotronVariants.isEmpty)
        XCTAssertFalse(vm.isNemotronModelAvailable)
        XCTAssertEqual(vm.nemotronModelStatus, .notDownloaded)
        XCTAssertEqual(
            vm.nemotronModelStatusDetail,
            "Nemotron 3.5 ASR Streaming 0.6B · Needs download before use."
        )
    }

    func testCohereCacheStatusMarksDownloadedModelInstalledWhenInactive() async throws {
        let vm = makeViewModel(cohereCached: { true })

        vm.refreshModelStatus()

        try await waitForModelStatusRefreshToFinish(vm)
        XCTAssertTrue(vm.isCohereModelDownloaded)
        XCTAssertEqual(vm.cohereModelStatus, .notLoaded)
        XCTAssertEqual(
            vm.cohereModelStatusDetail,
            "Cohere Transcribe 03-2026 · Installed locally, loads when selected."
        )
    }

    func testCohereCacheStatusMarksMissingModelNotDownloaded() async throws {
        let vm = makeViewModel(cohereCached: { false })

        vm.refreshModelStatus()

        try await waitForModelStatusRefreshToFinish(vm)
        XCTAssertFalse(vm.isCohereModelDownloaded)
        XCTAssertEqual(vm.cohereModelStatus, .notDownloaded)
        XCTAssertEqual(
            vm.cohereModelStatusDetail,
            "Cohere Transcribe 03-2026 · Needs download before use."
        )
    }

    func testCoherePartialCacheRemainsNotDownloadedButCanBeDeleted() async throws {
        let vm = makeViewModel(
            cohereCached: { false },
            cohereCacheDirectoryExists: { true }
        )

        vm.refreshModelStatus()

        try await waitForModelStatusRefreshToFinish(vm)
        XCTAssertFalse(vm.isCohereModelDownloaded)
        XCTAssertEqual(vm.cohereModelStatus, .notDownloaded)
        XCTAssertTrue(vm.cohereCacheDirectoryExists)
        XCTAssertTrue(vm.canDeleteCohereModel)
    }

    func testRefreshModelStatusPreservesCohereDownloadState() async throws {
        let recorder = CohereDiskStateRecorder(cached: false, cacheDirectoryExists: true)
        let vm = makeViewModel(
            cohereCached: { recorder.isCached() },
            cohereCacheDirectoryExists: { recorder.cacheDirectoryExists() }
        )
        vm.configure(sttClient: MockSTTClient())
        vm.cohereDownloading = true
        vm.cohereModelStatus = .repairing
        vm.cohereModelStatusDetail = "Downloading Cohere Transcribe..."
        vm.cohereCacheDirectoryExists = false

        vm.refreshModelStatus()

        try await waitForModelStatusRefreshToFinish(vm)
        XCTAssertTrue(recorder.didCheckCohere)
        XCTAssertEqual(vm.cohereModelStatus, .repairing)
        XCTAssertEqual(vm.cohereModelStatusDetail, "Downloading Cohere Transcribe...")
        XCTAssertFalse(vm.cohereCacheDirectoryExists)
    }

    func testRefreshStartedDuringCohereDownloadDoesNotOverwriteFailureAfterDownloadEnds() async throws {
        let recorder = BlockingCohereDiskStateRecorder(cached: true, cacheDirectoryExists: true)
        let vm = makeViewModel(
            cohereCached: { recorder.isCached() },
            cohereCacheDirectoryExists: { recorder.cacheDirectoryExists() }
        )
        vm.configure(sttClient: MockSTTClient())
        vm.cohereDownloading = true
        vm.cohereModelStatus = .repairing
        vm.cohereModelStatusDetail = "Downloading Cohere Transcribe..."
        vm.cohereCacheDirectoryExists = false

        vm.refreshModelStatus()
        try await waitUntil { recorder.cacheCheckStarted }

        vm.cohereDownloading = false
        vm.cohereModelStatus = .failed
        vm.cohereModelStatusDetail = "Download failed"

        recorder.release()

        try await waitUntil { recorder.didCheckCohere && vm.parakeetStatus != .checking }
        XCTAssertEqual(vm.cohereModelStatus, .failed)
        XCTAssertEqual(vm.cohereModelStatusDetail, "Download failed")
        XCTAssertFalse(vm.cohereCacheDirectoryExists)
    }

    func testRefreshModelStatusPreservesCohereDeleteState() async throws {
        let recorder = CohereDiskStateRecorder(cached: true, cacheDirectoryExists: true)
        let vm = makeViewModel(
            cohereCached: { recorder.isCached() },
            cohereCacheDirectoryExists: { recorder.cacheDirectoryExists() }
        )
        vm.configure(sttClient: MockSTTClient())
        vm.cohereDeleting = true
        vm.cohereModelStatus = .notDownloaded
        vm.cohereModelStatusDetail = "Deleting Cohere Transcribe..."
        vm.cohereCacheDirectoryExists = false

        vm.refreshModelStatus()

        try await waitForModelStatusRefreshToFinish(vm)
        XCTAssertTrue(recorder.didCheckCohere)
        XCTAssertEqual(vm.cohereModelStatus, .notDownloaded)
        XCTAssertEqual(vm.cohereModelStatusDetail, "Deleting Cohere Transcribe...")
        XCTAssertFalse(vm.cohereCacheDirectoryExists)
    }

    func testActiveReadyCohereReportsLoadedInMemory() async throws {
        SpeechEnginePreference.cohere.save(to: defaults)
        let vm = makeViewModel(cohereCached: { true })
        let stt = MockSTTClient()
        await stt.setReady(true)
        vm.configure(sttClient: stt)

        vm.refreshModelStatus()

        try await waitUntil { vm.cohereModelStatus == .ready }
        XCTAssertEqual(vm.cohereModelStatusDetail, "Cohere Transcribe 03-2026 · Loaded in memory.")
    }

    func testDeleteCohereModelUsesInjectedDeleterAndRefreshesStatus() async throws {
        let recorder = CohereDeleteRecorder()
        let vm = makeViewModel(
            cohereCached: { recorder.isCached },
            deleteCohere: {
                recorder.delete()
                return true
            }
        )
        vm.cohereModelStatus = .notLoaded

        vm.deleteCohereModel()

        try await waitUntil { recorder.deleteCount == 1 && vm.cohereModelStatus == .notDownloaded }
        XCTAssertFalse(vm.isCohereModelDownloaded)
        XCTAssertEqual(vm.cohereModelStatusDetail, "Cohere Transcribe 03-2026 · Needs download before use.")
    }

    func testDeleteCohereModelAllowsFailedPartialDownloadCleanup() async throws {
        let recorder = CohereDeleteRecorder()
        let vm = makeViewModel(
            cohereCached: { false },
            cohereCacheDirectoryExists: { recorder.isCached },
            deleteCohere: {
                recorder.delete()
                return true
            }
        )
        vm.cohereModelStatus = .failed
        vm.cohereCacheDirectoryExists = true

        vm.deleteCohereModel()

        try await waitUntil { recorder.deleteCount == 1 && vm.cohereModelStatus == .notDownloaded }
        XCTAssertFalse(vm.canDeleteCohereModel)
        XCTAssertEqual(vm.cohereModelStatusDetail, "Cohere Transcribe 03-2026 · Needs download before use.")
    }

    func testDeleteCohereModelBlocksConcurrentDeleteAndDownloadUntilDiskWorkFinishes() async throws {
        let recorder = BlockingCohereDeleteRecorder()
        let vm = makeViewModel(
            cohereCached: { recorder.isCached },
            deleteCohere: {
                recorder.delete()
                return true
            }
        )
        vm.cohereModelStatus = .notLoaded

        vm.deleteCohereModel()
        try await waitUntil { recorder.deleteStarted && vm.cohereDeleting }

        vm.deleteCohereModel()
        vm.downloadCohereModel()

        XCTAssertEqual(recorder.deleteCount, 1)
        XCTAssertTrue(vm.cohereDeleting)
        XCTAssertFalse(vm.cohereDownloading)
        XCTAssertEqual(vm.cohereModelStatus, .notDownloaded)

        recorder.finishDelete()
        try await waitUntil { !vm.cohereDeleting && vm.cohereModelStatus == .notDownloaded }
        XCTAssertFalse(vm.canDeleteCohereModel)
    }

    func testRefreshModelStatusPassesStoredNemotronLanguageToCachedStub() async throws {
        SpeechEnginePreference.saveNemotronDefaultLanguage("en_US", defaults: defaults)
        let recorder = NemotronCacheCheckRecorder()
        let vm = makeViewModel(nemotronCached: { variant, language in
            recorder.record(variant, language)
            return variant == .english1120
        })

        vm.refreshModelStatus()

        try await waitUntil { vm.downloadedNemotronVariants == [.english1120] }
        XCTAssertEqual(vm.downloadedNemotronVariants, [.english1120])
        XCTAssertTrue(recorder.calls.contains { $0.variant == .multilingual1120 && $0.language == "en-US" })
        XCTAssertTrue(recorder.calls.contains { $0.variant == .english1120 && $0.language == "en-US" })
    }

    func testIsWhisperModelDownloadedReflectsPublicStatus() {
        let vm = makeViewModel()

        vm.whisperModelStatus = .notDownloaded
        XCTAssertFalse(vm.isWhisperModelDownloaded)

        vm.whisperModelStatus = .notLoaded
        XCTAssertTrue(vm.isWhisperModelDownloaded)

        vm.whisperModelStatus = .ready
        XCTAssertTrue(vm.isWhisperModelDownloaded)
    }

    func testIsCohereModelDownloadedReflectsPublicStatus() {
        let vm = makeViewModel()

        vm.cohereModelStatus = .notDownloaded
        XCTAssertFalse(vm.isCohereModelDownloaded)

        vm.cohereModelStatus = .notLoaded
        XCTAssertTrue(vm.isCohereModelDownloaded)

        vm.cohereModelStatus = .ready
        XCTAssertTrue(vm.isCohereModelDownloaded)
    }

    // MARK: - Stalled engine switch (issue #952)

    func testNeverReturningWhisperSwitchBecomesStalledWithoutClearingBusy() async throws {
        let stt = MockSTTClient()
        await stt.configureSpeechEngineSwitchHang()
        let vm = makeViewModel()
        vm.configure(sttClient: stt, speechEngineSwitcher: stt)
        vm.whisperModelStatus = .notLoaded
        vm.speechEngineSwitchStallTimeout = .milliseconds(40)

        vm.speechEnginePreference = .whisper

        try await waitUntil { vm.speechEngineSwitchStalled }
        XCTAssertTrue(
            vm.speechEngineSwitching, "Core ML is still compiling; Settings must not pretend the switch finished")
        XCTAssertFalse(vm.speechEngineSwitchFinishingInBackground)
        XCTAssertEqual(vm.speechEnginePreference, .whisper)
        XCTAssertEqual(SpeechEnginePreference.current(defaults: defaults), .parakeet)
        XCTAssertTrue(
            vm.speechEngineSwitchDetail?.localizedCaseInsensitiveContains("cannot be interrupted") == true,
            "stalled copy must not pretend Core ML was cancelled, got: \(vm.speechEngineSwitchDetail ?? "nil")"
        )

        await stt.completeHungSpeechEngineSwitch()
        try await waitUntil { !vm.speechEngineSwitching }
        let committed = await stt.committedSpeechEnginePreferenceSnapshot()
        XCTAssertEqual(committed, .whisper)
    }

    func testLeavingStalledWhisperSwitchRestoresPreviousEngineWithoutAwaitingCoreML() async throws {
        let stt = MockSTTClient()
        await stt.configureSpeechEngineSwitchHang()
        let vm = makeViewModel()
        vm.configure(sttClient: stt, speechEngineSwitcher: stt)
        vm.whisperModelStatus = .notLoaded
        vm.speechEngineSwitchStallTimeout = .milliseconds(40)

        vm.speechEnginePreference = .whisper
        try await waitUntil { vm.speechEngineSwitchStalled }

        vm.leaveStalledSpeechEngineSwitch()

        XCTAssertFalse(vm.speechEngineSwitching)
        XCTAssertFalse(vm.speechEngineSwitchStalled)
        XCTAssertTrue(vm.speechEngineSwitchFinishingInBackground)
        XCTAssertEqual(vm.abandonedSpeechEngineSwitchTarget, .whisper)
        XCTAssertEqual(vm.speechEngineSwitchAvailability, .switchInProgress)
        XCTAssertEqual(vm.speechEnginePreference, .parakeet)
        XCTAssertEqual(SpeechEnginePreference.current(defaults: defaults), .parakeet)
        let switches = await stt.speechEngineSwitchesSnapshot()
        XCTAssertEqual(switches, [.whisper])
        let committedBeforeResume = await stt.committedSpeechEnginePreferenceSnapshot()
        XCTAssertNil(committedBeforeResume)

        await stt.completeHungSpeechEngineSwitch()
        try await waitUntil { !vm.speechEngineSwitchFinishingInBackground }
        let committedAfterResume = await stt.committedSpeechEnginePreferenceSnapshot()
        XCTAssertNil(committedAfterResume)
    }

    func testLateHungWhisperSwitchSuccessDoesNotOverrideLeave() async throws {
        let stt = MockSTTClient()
        await stt.configureSpeechEngineSwitchHang()
        let vm = makeViewModel()
        vm.configure(sttClient: stt, speechEngineSwitcher: stt)
        vm.whisperModelStatus = .notLoaded
        vm.speechEngineSwitchStallTimeout = .milliseconds(40)

        vm.speechEnginePreference = .whisper
        try await waitUntil { vm.speechEngineSwitchStalled }
        vm.leaveStalledSpeechEngineSwitch()
        XCTAssertTrue(vm.speechEngineSwitchFinishingInBackground)

        await stt.completeHungSpeechEngineSwitch()
        try await waitUntil { !vm.speechEngineSwitchFinishingInBackground }

        XCTAssertEqual(vm.speechEnginePreference, .parakeet)
        XCTAssertEqual(SpeechEnginePreference.current(defaults: defaults), .parakeet)
        XCTAssertFalse(vm.speechEngineSwitching)
        let committed = await stt.committedSpeechEnginePreferenceSnapshot()
        XCTAssertNil(
            committed,
            "Late Core ML success after leave must not persist Whisper"
        )
    }

    func testHealthyWhisperSwitchWithShortStallTimeoutDoesNotStall() async throws {
        let stt = MockSTTClient()
        let vm = makeViewModel()
        vm.configure(sttClient: stt, speechEngineSwitcher: stt)
        vm.whisperModelStatus = .notLoaded
        vm.speechEngineSwitchStallTimeout = .seconds(60)

        vm.speechEnginePreference = .whisper
        try await waitUntil(timeout: .milliseconds(300)) { !vm.speechEngineSwitching }

        XCTAssertFalse(vm.speechEngineSwitchStalled)
        XCTAssertEqual(vm.speechEnginePreference, .whisper)
        XCTAssertEqual(SpeechEnginePreference.current(defaults: defaults), .whisper)
    }

    func testNewSwitchAttemptWhileFinishingInBackgroundIsBlockedAtViewModelBoundary() async throws {
        let stt = MockSTTClient()
        await stt.configureSpeechEngineSwitchHang()
        let vm = makeViewModel()
        vm.configure(sttClient: stt, speechEngineSwitcher: stt)
        vm.whisperModelStatus = .notLoaded
        vm.speechEngineSwitchStallTimeout = .milliseconds(40)

        vm.speechEnginePreference = .whisper
        try await waitUntil { vm.speechEngineSwitchStalled }
        vm.leaveStalledSpeechEngineSwitch()
        XCTAssertTrue(vm.speechEngineSwitchFinishingInBackground)

        // A caller that sets the public preference directly, bypassing the
        // View-layer availability pre-check, must still be refused.
        vm.speechEnginePreference = .cohere

        XCTAssertTrue(
            vm.speechEngineSwitchFinishingInBackground,
            "the residual still-compiling banner must survive an attempted switch while Core ML is finishing"
        )
        XCTAssertEqual(vm.speechEnginePreference, .parakeet)
        XCTAssertEqual(vm.speechEngineSwitchAvailability, .switchInProgress)
        XCTAssertEqual(
            vm.speechEngineError,
            EngineSettingsViewModel.speechEngineSwitchUnavailableMessage(for: .switchInProgress)
        )
        let switches = await stt.speechEngineSwitchesSnapshot()
        XCTAssertEqual(
            switches, [.whisper],
            "no second engine switch should have been started while one was finishing in background"
        )

        await stt.completeHungSpeechEngineSwitch()
        try await waitUntil { !vm.speechEngineSwitchFinishingInBackground }
    }

    func testLeaveStalledSwitchIsNoOpWhenNotStalled() {
        let vm = makeViewModel()
        vm.speechEngineSwitching = true
        vm.speechEnginePreference = .parakeet

        vm.leaveStalledSpeechEngineSwitch()

        XCTAssertTrue(vm.speechEngineSwitching)
        XCTAssertEqual(vm.speechEnginePreference, .parakeet)
        XCTAssertFalse(vm.speechEngineSwitchFinishingInBackground)
    }
}

private final class NemotronCacheCheckRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recordedCalls: [(variant: NemotronModelVariant, language: String?)] = []

    func record(_ variant: NemotronModelVariant, _ language: String?) {
        lock.lock()
        recordedCalls.append((variant, language))
        lock.unlock()
    }

    var calls: [(variant: NemotronModelVariant, language: String?)] {
        lock.lock()
        defer { lock.unlock() }
        return recordedCalls
    }
}

private final class CohereDeleteRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var cached = true
    private var deletes = 0

    var isCached: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cached
    }

    var deleteCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return deletes
    }

    func delete() {
        lock.lock()
        deletes += 1
        cached = false
        lock.unlock()
    }
}

private final class CohereDiskStateRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private let cached: Bool
    private let directoryExists: Bool
    private var cacheCheckCount = 0
    private var directoryCheckCount = 0

    init(cached: Bool, cacheDirectoryExists: Bool) {
        self.cached = cached
        self.directoryExists = cacheDirectoryExists
    }

    var didCheckCohere: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cacheCheckCount > 0 && directoryCheckCount > 0
    }

    func isCached() -> Bool {
        lock.lock()
        cacheCheckCount += 1
        let value = cached
        lock.unlock()
        return value
    }

    func cacheDirectoryExists() -> Bool {
        lock.lock()
        directoryCheckCount += 1
        let value = directoryExists
        lock.unlock()
        return value
    }
}

private final class BlockingCohereDiskStateRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private let releaseSemaphore = DispatchSemaphore(value: 0)
    private let cached: Bool
    private let directoryExists: Bool
    private var cacheCheckCount = 0
    private var directoryCheckCount = 0
    /// Once released, later checks (one per Cohere checkpoint) pass straight
    /// through instead of each waiting out the timeout.
    private var released = false

    init(cached: Bool, cacheDirectoryExists: Bool) {
        self.cached = cached
        self.directoryExists = cacheDirectoryExists
    }

    var cacheCheckStarted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cacheCheckCount > 0
    }

    var didCheckCohere: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cacheCheckCount > 0 && directoryCheckCount > 0
    }

    func release() {
        lock.lock()
        released = true
        lock.unlock()
        releaseSemaphore.signal()
    }

    func isCached() -> Bool {
        lock.lock()
        cacheCheckCount += 1
        let alreadyReleased = released
        lock.unlock()
        if !alreadyReleased {
            _ = releaseSemaphore.wait(timeout: .now() + 1)
        }
        return cached
    }

    func cacheDirectoryExists() -> Bool {
        lock.lock()
        directoryCheckCount += 1
        lock.unlock()
        return directoryExists
    }
}

private final class BlockingCohereDeleteRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private let releaseSemaphore = DispatchSemaphore(value: 0)
    private var cached = true
    private var deletes = 0
    private var started = false

    var isCached: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cached
    }

    var deleteStarted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return started
    }

    var deleteCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return deletes
    }

    func delete() {
        lock.lock()
        started = true
        deletes += 1
        lock.unlock()
        releaseSemaphore.wait()
        lock.lock()
        cached = false
        lock.unlock()
    }

    func finishDelete() {
        releaseSemaphore.signal()
    }
}

private final class CohereVariantDeleteRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var deletedVariants: [CohereModelVariant] = []

    var deleted: [CohereModelVariant] {
        lock.lock()
        defer { lock.unlock() }
        return deletedVariants
    }

    func record(_ variant: CohereModelVariant) -> Bool {
        lock.lock()
        deletedVariants.append(variant)
        lock.unlock()
        return true
    }
}
