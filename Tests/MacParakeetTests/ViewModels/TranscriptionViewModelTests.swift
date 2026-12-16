import XCTest
@testable import MacParakeetCore
@testable import MacParakeetViewModels

private final class SlowFirstSpeakerUpdateFailure: @unchecked Sendable {
    private let lock = NSLock()
    private var startedFirstUpdate = false
    private var updateCount = 0

    var firstUpdateStarted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return startedFirstUpdate
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return updateCount
    }

    func handleUpdate(id _: UUID, speakers _: [SpeakerInfo]?) throws {
        let callNumber: Int
        lock.lock()
        updateCount += 1
        callNumber = updateCount
        if callNumber == 1 {
            startedFirstUpdate = true
        }
        lock.unlock()

        if callNumber == 1 {
            Thread.sleep(forTimeInterval: 0.2)
            throw NSError(domain: "test", code: 1)
        }
    }
}

private actor RetranscriptionCardGenerator: CardGenerating {
    private(set) var transcriptionIDs: [UUID] = []

    func generate(transcriptionId: UUID, force _: Bool) async throws -> CardGenerationOutcome {
        transcriptionIDs.append(transcriptionId)
        return CardGenerationOutcome(card: nil, usage: nil, wasSkipped: true)
    }
}

private final class SlowFirstSpeakerUpdateSuccess: @unchecked Sendable {
    private let lock = NSLock()
    private var startedFirstUpdate = false
    private var updateCount = 0

    var firstUpdateStarted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return startedFirstUpdate
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return updateCount
    }

    func handleUpdate(id _: UUID, speakers _: [SpeakerInfo]?) {
        let callNumber: Int
        lock.lock()
        updateCount += 1
        callNumber = updateCount
        if callNumber == 1 {
            startedFirstUpdate = true
        }
        lock.unlock()

        if callNumber == 1 {
            Thread.sleep(forTimeInterval: 0.2)
        }
    }
}

private final class FailSecondSpeakerUpdate: @unchecked Sendable {
    private let lock = NSLock()
    private var updateCount = 0

    func handleUpdate() throws {
        lock.lock()
        updateCount += 1
        let callNumber = updateCount
        lock.unlock()

        if callNumber == 2 {
            throw NSError(domain: "TranscriptionViewModelTests", code: 1)
        }
    }
}

private enum LocalTitleRenameTestError: Error {
    case persistenceFailed
}

@MainActor
final class TranscriptionViewModelTests: XCTestCase {
    var viewModel: TranscriptionViewModel!
    var mockService: MockTranscriptionService!
    var mockRepo: MockTranscriptionRepository!
    var mockPromptResultRepo: MockPromptResultRepository!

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

    private func waitUntilAsync(
        timeout: Duration = .seconds(1),
        pollInterval: Duration = .milliseconds(10),
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () async -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while !(await condition()) {
            if clock.now >= deadline {
                XCTFail("Timed out waiting for condition", file: file, line: line)
                return
            }
            try await Task.sleep(for: pollInterval)
        }
    }

    override func setUp() {
        mockRepo = MockTranscriptionRepository()
        mockService = MockTranscriptionService(retranscriptionRepository: mockRepo)
        mockPromptResultRepo = MockPromptResultRepository()
        viewModel = TranscriptionViewModel()
    }

    // MARK: - Configure

    func testConfigureLoadsTranscriptions() {
        let t = Transcription(fileName: "test.mp3", rawTranscript: "Hello", status: .completed)
        mockRepo.transcriptions = [t]

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)

        XCTAssertEqual(viewModel.transcriptions.count, 1)
        XCTAssertEqual(viewModel.transcriptions[0].fileName, "test.mp3")
    }

    func testConfigureWithEmptyRepo() {
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)

        XCTAssertTrue(viewModel.transcriptions.isEmpty)
    }

    // MARK: - Transcribe File

    func testTranscribeFileUpdatesState() async throws {
        let expectedResult = Transcription(
            fileName: "audio.mp3",
            rawTranscript: "Transcribed text",
            status: .completed
        )
        await mockService.configure(result: expectedResult)

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)

        let url = URL(fileURLWithPath: "/tmp/audio.mp3")
        viewModel.transcribeFile(url: url)

        // The transcribeFile method uses a Task internally, so the state should be set synchronously first
        XCTAssertTrue(viewModel.isTranscribing, "Should be transcribing immediately after call")
        XCTAssertEqual(viewModel.progress, "Preparing...")
        XCTAssertNil(viewModel.errorMessage)

        // Wait for the async task to complete
        try await Task.sleep(for: .milliseconds(200))

        XCTAssertFalse(viewModel.isTranscribing, "Should not be transcribing after completion")
        XCTAssertEqual(viewModel.progress, "")
        XCTAssertNotNil(viewModel.currentTranscription)
        XCTAssertEqual(viewModel.currentTranscription?.rawTranscript, "Transcribed text")
    }

    func testExactNextRunSpeakerCountAppliesToOneFileThenResetsToAuto() async throws {
        let suiteName = makeIsolatedDefaultsSuite("TranscriptionViewModelTests-")
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.set(true, forKey: UserDefaultsAppRuntimePreferences.speakerDiarizationKey)
        viewModel = TranscriptionViewModel(defaults: defaults)
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)

        viewModel.nextRunSpeakerSelection = .exact(2)
        viewModel.transcribeFile(url: URL(fileURLWithPath: "/tmp/interview.wav"))
        XCTAssertEqual(viewModel.nextRunSpeakerSelection, .automatic)
        try await waitUntil { !self.viewModel.isTranscribing }

        viewModel.transcribeFile(url: URL(fileURLWithPath: "/tmp/later.wav"))
        try await waitUntil { !self.viewModel.isTranscribing }

        let selections = await mockService.transcriptionSpeakerSelections
        let callCount = await mockService.transcribeCallCount
        XCTAssertEqual(selections, [.exact(2)], "Only the first run carries the count")
        XCTAssertEqual(callCount, 2)
    }

    func testNextRunSpeakerCountIsIgnoredWhenSpeakerDetectionIsOff() async throws {
        let suiteName = makeIsolatedDefaultsSuite("TranscriptionViewModelTests-")
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.set(false, forKey: UserDefaultsAppRuntimePreferences.speakerDiarizationKey)
        viewModel = TranscriptionViewModel(defaults: defaults)
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)

        viewModel.nextRunSpeakerSelection = .exact(3)
        viewModel.transcribeFile(url: URL(fileURLWithPath: "/tmp/interview.wav"))
        try await waitUntil { !self.viewModel.isTranscribing }

        let selections = await mockService.transcriptionSpeakerSelections
        let callCount = await mockService.transcribeCallCount
        XCTAssertTrue(selections.isEmpty, "A hidden count must not turn speaker detection back on")
        XCTAssertEqual(callCount, 1)
        XCTAssertEqual(viewModel.nextRunSpeakerSelection, .automatic)
    }

    func testAutomaticNextRunSpeakerCountUsesPlainTranscription() async throws {
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)

        viewModel.transcribeFile(url: URL(fileURLWithPath: "/tmp/interview.wav"))
        try await waitUntil { !self.viewModel.isTranscribing }

        let selections = await mockService.transcriptionSpeakerSelections
        let callCount = await mockService.transcribeCallCount
        XCTAssertTrue(selections.isEmpty)
        XCTAssertEqual(callCount, 1)
    }

    func testExactNextRunSpeakerCountAppliesToMediaLink() async throws {
        let suiteName = makeIsolatedDefaultsSuite("TranscriptionViewModelTests-")
        let defaults = UserDefaults(suiteName: suiteName)!
        viewModel = TranscriptionViewModel(defaults: defaults)
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.urlInput = "https://youtu.be/dQw4w9WgXcQ"

        viewModel.nextRunSpeakerSelection = .exact(4)
        viewModel.transcribeURL()
        XCTAssertEqual(viewModel.nextRunSpeakerSelection, .automatic)
        try await waitUntil { !self.viewModel.isTranscribing }

        let selections = await mockService.transcriptionSpeakerSelections
        let urlCallCount = await mockService.transcribeURLCallCount
        XCTAssertEqual(selections, [.exact(4)])
        XCTAssertEqual(urlCallCount, 1)
    }

    func testExactNextRunSpeakerCountBypassesSavedVideoAndRunsFresh() async throws {
        let saved = Transcription(
            fileName: "Saved video",
            rawTranscript: "Old",
            status: .completed,
            sourceURL: "https://youtu.be/dQw4w9WgXcQ"
        )
        mockRepo.transcriptions = [saved]
        let suiteName = makeIsolatedDefaultsSuite("TranscriptionViewModelTests-")
        viewModel = TranscriptionViewModel(defaults: UserDefaults(suiteName: suiteName)!)
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.urlInput = "https://youtu.be/dQw4w9WgXcQ"

        viewModel.nextRunSpeakerSelection = .exact(2)
        viewModel.transcribeURL()
        XCTAssertEqual(viewModel.nextRunSpeakerSelection, .automatic)
        try await waitUntil { !self.viewModel.isTranscribing }

        let selections = await mockService.transcriptionSpeakerSelections
        let urlCallCount = await mockService.transcribeURLCallCount
        XCTAssertEqual(selections, [.exact(2)])
        XCTAssertEqual(urlCallCount, 1)
    }

    func testAutomaticSpeakerCountStillReusesSavedVideo() async throws {
        let saved = Transcription(
            fileName: "Saved video",
            rawTranscript: "Old",
            status: .completed,
            sourceURL: "https://youtu.be/dQw4w9WgXcQ"
        )
        mockRepo.transcriptions = [saved]
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.urlInput = "https://youtu.be/dQw4w9WgXcQ"

        viewModel.transcribeURL()

        let urlCallCount = await mockService.transcribeURLCallCount
        XCTAssertEqual(urlCallCount, 0)
        XCTAssertEqual(viewModel.currentTranscription?.id, saved.id)
    }

    func testTranscribeFileErrorHandling() async throws {
        await mockService.configure(
            error: NSError(
                domain: "test", code: 1,
                userInfo: [
                    NSLocalizedDescriptionKey: "Transcription failed"
                ]))

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)

        let url = URL(fileURLWithPath: "/tmp/audio.mp3")
        viewModel.transcribeFile(url: url)

        XCTAssertTrue(viewModel.isTranscribing)

        // Wait for the async task to complete
        try await Task.sleep(for: .milliseconds(200))

        XCTAssertFalse(viewModel.isTranscribing, "Should not be transcribing after error")
        XCTAssertEqual(viewModel.progress, "")
        XCTAssertNotNil(viewModel.errorMessage, "Error message should be set")
        XCTAssertEqual(viewModel.errorMessage, "Transcription failed")
        XCTAssertNil(viewModel.currentTranscription, "No transcription on error")
        XCTAssertNil(
            viewModel.errorDetail,
            "File failures carry no source link, so the copy button falls back to the headline"
        )
    }

    // MARK: - URL failure diagnostics

    func testURLFailureDiagnosticIncludesLinkAndEnvironment() {
        let system = SystemInfo(
            appVersion: "0.6.21",
            buildNumber: "20260607023821",
            gitCommit: "abc1234",
            buildSource: "release",
            macOSVersion: "26.5.0",
            chipType: "Apple M4 Pro"
        )

        let diagnostic = TranscriptionViewModel.urlFailureDiagnostic(
            message: "Download failed: ERROR: [generic] HTTP Error 404: Not Found",
            url: "https://www.tiktok.com/@tiktok/video/7647963131938901278",
            platform: .tiktok,
            system: system
        )

        // Headline leads, so a truncated read still shows the error first.
        XCTAssertTrue(diagnostic.hasPrefix("Download failed:"))
        XCTAssertTrue(diagnostic.contains("URL: https://www.tiktok.com/@tiktok/video/7647963131938901278"))
        XCTAssertTrue(diagnostic.contains("Platform: TikTok"))
        XCTAssertTrue(diagnostic.contains("App: 0.6.21 (20260607023821)"))
        XCTAssertTrue(diagnostic.contains("macOS 26.5.0"))
        XCTAssertTrue(diagnostic.contains("Apple M4 Pro"))
    }

    func testURLFailureDiagnosticLabelsUnrecognizedLink() {
        let system = SystemInfo(
            appVersion: "1.0.0",
            buildNumber: "1",
            gitCommit: "x",
            buildSource: "dev",
            macOSVersion: "14.5.0",
            chipType: "Apple M1"
        )

        let diagnostic = TranscriptionViewModel.urlFailureDiagnostic(
            message: "Download failed: ERROR",
            url: "https://example.com/about",
            platform: nil,
            system: system
        )

        XCTAssertTrue(diagnostic.contains("URL: https://example.com/about"))
        XCTAssertTrue(diagnostic.contains("Platform: Unrecognized link"))
    }

    func testTranscribeURLFailurePopulatesErrorDetailWithLink() async throws {
        await mockService.configure(
            error: NSError(
                domain: "test", code: 1,
                userInfo: [
                    NSLocalizedDescriptionKey: "Download failed: ERROR: [generic] HTTP Error 404: Not Found"
                ]))

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        let link = "https://www.tiktok.com/@tiktok/video/7647963131938901278"
        viewModel.urlInput = link

        viewModel.transcribeURL()
        try await waitUntil { !self.viewModel.isTranscribing }

        XCTAssertEqual(viewModel.errorMessage, "Download failed: ERROR: [generic] HTTP Error 404: Not Found")
        let detail = try XCTUnwrap(viewModel.errorDetail)
        XCTAssertTrue(detail.hasPrefix("Download failed:"))
        XCTAssertTrue(detail.contains("URL: \(link)"), "Diagnostic should carry the source link")
        XCTAssertTrue(detail.contains("Platform: TikTok"))
    }

    func testNonURLErrorAfterURLFailureClearsStaleDetail() async throws {
        // A URL failure populates errorDetail with that link's diagnostic...
        await mockService.configure(
            error: NSError(
                domain: "test", code: 1,
                userInfo: [
                    NSLocalizedDescriptionKey: "Download failed: ERROR 404"
                ]))
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.urlInput = "https://www.tiktok.com/@tiktok/video/7647963131938901278"
        viewModel.transcribeURL()
        try await waitUntil { !self.viewModel.isTranscribing }
        XCTAssertNotNil(viewModel.errorDetail)

        // ...and a later non-URL error (here: an unsupported-file drop, which sets
        // only errorMessage) must NOT leave the stale URL diagnostic behind, or the
        // copy button would copy the previous link under an unrelated error.
        let accepted = viewModel.transcribeFiles(urls: [URL(fileURLWithPath: "/tmp/note.xyz")])
        XCTAssertTrue(accepted, "Discovery is admitted before checking supported types")
        try await waitUntil { !self.viewModel.isDiscoveringFiles }
        XCTAssertNotNil(viewModel.errorMessage, "Unsupported-drop headline is shown")
        XCTAssertNil(viewModel.errorDetail, "Stale URL diagnostic must be cleared")
    }

    func testTranscribeFileProgressMessage() async throws {
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)

        let url = URL(fileURLWithPath: "/tmp/myfile.wav")
        viewModel.transcribeFile(url: url)

        XCTAssertEqual(viewModel.progress, "Preparing...", "Initial progress should be 'Preparing...'")
    }

    func testTranscribeFileProgressSublineUsesFinalEngineSnapshot() async throws {
        let suiteName = makeIsolatedDefaultsSuite("TranscriptionViewModelTests-")
        let defaults = UserDefaults(suiteName: suiteName)!
        SpeechEnginePreference.parakeet.save(to: defaults)
        SpeechEnginePreference.saveFinalTranscriptionOverride(.whisper, defaults: defaults)
        SpeechEnginePreference.saveWhisperModelVariant(
            SpeechEnginePreference.defaultWhisperModelVariant, defaults: defaults)
        viewModel = TranscriptionViewModel(defaults: defaults)
        let expectedSubline =
            "Whisper \(SpeechEnginePreference.friendlyVariantName(SpeechEnginePreference.defaultWhisperModelVariant)) · Local Core ML"
        await mockService.configureProgress(phases: [.transcribing(percent: 42)])
        await mockService.configureDelay(milliseconds: 250)
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)

        viewModel.transcribeFile(url: URL(fileURLWithPath: "/tmp/myfile.wav"))

        try await waitUntil {
            self.viewModel.progressSubline == expectedSubline
        }
        XCTAssertEqual(viewModel.progressHeadline, "Running speech recognition")

        viewModel.cancelTranscription()
        try await waitUntil { !self.viewModel.isTranscribing }
    }

    func testTranscribeFileShowsIndeterminateWhisperModelPreparation() async throws {
        let suiteName = makeIsolatedDefaultsSuite("TranscriptionViewModelTests-")
        let defaults = UserDefaults(suiteName: suiteName)!
        SpeechEnginePreference.whisper.save(to: defaults)
        viewModel = TranscriptionViewModel(defaults: defaults)
        await mockService.configureProgress(phases: [.preparingSpeechModel])
        await mockService.configureDelay(milliseconds: 250)
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)

        viewModel.transcribeFile(url: URL(fileURLWithPath: "/tmp/myfile.wav"))

        try await waitUntil { self.viewModel.progressPhase == .preparingSpeechModel }
        XCTAssertEqual(viewModel.progress, "Preparing speech model...")
        XCTAssertEqual(viewModel.progressHeadline, "Preparing speech model")
        XCTAssertEqual(
            viewModel.progressSubline,
            "First use may take several minutes while Core ML optimizes Whisper."
        )
        XCTAssertNil(viewModel.transcriptionProgress)

        viewModel.cancelTranscription()
        try await waitUntil { !self.viewModel.isTranscribing }
    }

    func testTranscribeFileProgressSublineUsesNemotronVariantSnapshot() async throws {
        let suiteName = makeIsolatedDefaultsSuite("TranscriptionViewModelTests-")
        let defaults = UserDefaults(suiteName: suiteName)!
        SpeechEnginePreference.nemotron.save(to: defaults)
        SpeechEnginePreference.saveNemotronModelVariant(.english1120, defaults: defaults)
        viewModel = TranscriptionViewModel(defaults: defaults)
        let expectedSubline = "Nemotron EN Beta · Local Core ML"
        await mockService.configureProgress(phases: [.transcribing(percent: 42)])
        await mockService.configureDelay(milliseconds: 250)
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)

        viewModel.transcribeFile(url: URL(fileURLWithPath: "/tmp/myfile.wav"))

        try await waitUntil {
            self.viewModel.progressSubline == expectedSubline
        }

        viewModel.cancelTranscription()
        try await waitUntil { !self.viewModel.isTranscribing }
    }

    func testTranscribeFileClearsErrorMessage() async throws {
        await mockService.configure(
            error: NSError(
                domain: "test", code: 1,
                userInfo: [
                    NSLocalizedDescriptionKey: "First error"
                ]))

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)

        // First transcription: error
        let url = URL(fileURLWithPath: "/tmp/audio.mp3")
        viewModel.transcribeFile(url: url)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNotNil(viewModel.errorMessage)

        // Second transcription: success
        let expectedResult = Transcription(
            fileName: "audio.mp3",
            rawTranscript: "OK",
            status: .completed
        )
        await mockService.configure(result: expectedResult)
        viewModel.transcribeFile(url: url)
        XCTAssertNil(viewModel.errorMessage, "Error should be cleared when starting new transcription")
    }

    func testCancelTranscriptionResetsToIdleWithoutError() async throws {
        let expectedResult = Transcription(
            fileName: "audio.mp3",
            rawTranscript: "Transcribed text",
            status: .completed
        )
        await mockService.configure(result: expectedResult)
        await mockService.configureDelay(milliseconds: 500)

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)

        let url = URL(fileURLWithPath: "/tmp/audio.mp3")
        viewModel.transcribeFile(url: url)

        XCTAssertTrue(viewModel.isTranscribing)

        viewModel.cancelTranscription()
        try await waitUntil { !self.viewModel.isTranscribing }

        XCTAssertFalse(viewModel.isTranscribing)
        XCTAssertEqual(viewModel.progress, "")
        XCTAssertNil(viewModel.errorMessage)
        XCTAssertNil(viewModel.currentTranscription)
    }

    func testStartingNewTranscriptionDoesNotReplaceInFlightRequest() async throws {
        let firstResult = Transcription(fileName: "first.mp3", rawTranscript: "First result", status: .completed)
        await mockService.configure(result: firstResult)
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        // Both admissions happen in the same MainActor turn, before the first
        // service task can finish; no timing assumption is needed.
        viewModel.transcribeFile(url: URL(fileURLWithPath: "/tmp/first.mp3"))
        viewModel.transcribeFile(url: URL(fileURLWithPath: "/tmp/second.mp3"))
        XCTAssertTrue(viewModel.isTranscribing)
        try await waitUntil { !self.viewModel.isTranscribing }
        let callCount = await mockService.transcribeCallCount
        XCTAssertEqual(callCount, 1)
        XCTAssertEqual(viewModel.currentTranscription?.fileName, "first.mp3")
    }

    // MARK: - Transcribe URL

    func testTranscribeURLUpdatesState() async throws {
        let expectedResult = Transcription(
            fileName: "YouTube Video",
            rawTranscript: "URL transcript",
            status: .completed,
            sourceURL: "https://youtu.be/dQw4w9WgXcQ"
        )
        await mockService.configure(result: expectedResult)

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.urlInput = "https://youtu.be/dQw4w9WgXcQ"

        viewModel.transcribeURL()

        XCTAssertTrue(viewModel.isTranscribing)
        XCTAssertEqual(viewModel.progress, "Preparing...")
        XCTAssertEqual(viewModel.urlInput, "")

        try await Task.sleep(for: .milliseconds(200))

        XCTAssertFalse(viewModel.isTranscribing)
        XCTAssertEqual(viewModel.progress, "")
        XCTAssertEqual(viewModel.currentTranscription?.rawTranscript, "URL transcript")
        let callCount = await mockService.transcribeURLCallCount
        XCTAssertEqual(callCount, 1)
    }

    func testTranscribeURLInvalidInputNoOp() async {
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        // Plain text (not a URL) must be a no-op. Any real http(s) URL is now
        // accepted and handed to yt-dlp — there is no platform allowlist — so the
        // no-op path only triggers on genuinely non-URL input.
        viewModel.urlInput = "just some notes, not a link"

        viewModel.transcribeURL()

        XCTAssertFalse(viewModel.isTranscribing)
        let callCount = await mockService.transcribeURLCallCount
        XCTAssertEqual(callCount, 0)
    }

    func testTranscribeGenericMediaURLStartsTranscription() async throws {
        // A non-YouTube/X/Podcast URL (e.g. Vimeo) is accepted and flows through
        // the generic yt-dlp download lane — there is no platform allowlist.
        let expectedResult = Transcription(
            fileName: "Vimeo video",
            rawTranscript: "Vimeo transcript",
            status: .completed,
            sourceURL: "https://vimeo.com/76979871"
        )
        await mockService.configure(result: expectedResult)

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.urlInput = "https://vimeo.com/76979871"
        XCTAssertTrue(viewModel.isValidURL)

        viewModel.transcribeURL()

        XCTAssertTrue(viewModel.isTranscribing)
        XCTAssertEqual(viewModel.urlInput, "")
        XCTAssertEqual(viewModel.sourceKind, .youtubeURL)

        try await Task.sleep(for: .milliseconds(200))

        XCTAssertFalse(viewModel.isTranscribing)
        XCTAssertEqual(viewModel.currentTranscription?.rawTranscript, "Vimeo transcript")
        let callCount = await mockService.transcribeURLCallCount
        XCTAssertEqual(callCount, 1)
    }

    func testTranscribeSchemelessRecognizedURLReachesServiceWithScheme() async throws {
        // Regression: a scheme-less recognized host (typed `vimeo.com/...`) passes
        // the GUI gate; it must reach the download layer normalized to https://,
        // otherwise the downloader's scheme-requiring guard rejects it mid-run.
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.urlInput = "vimeo.com/76979871"
        XCTAssertTrue(viewModel.isValidURL)

        viewModel.transcribeURL()
        // Placeholder is labelled from the recognized platform.
        XCTAssertEqual(viewModel.transcribingFileName, "Vimeo video")

        try await Task.sleep(for: .milliseconds(200))

        let lastURL = await mockService.lastURLString
        XCTAssertEqual(lastURL, "https://vimeo.com/76979871")
    }

    func testTranscribeAudioFirstAndUnknownPlaceholders() async throws {
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)

        // Audio-first recognized host → "<Platform> audio".
        viewModel.urlInput = "https://soundcloud.com/artist/track"
        viewModel.transcribeURL()
        XCTAssertEqual(viewModel.transcribingFileName, "SoundCloud audio")
        viewModel.cancelTranscription()

        try await waitUntil { !self.viewModel.isTranscribing }
        // Unrecognized but downloadable URL → generic "Video".
        viewModel.urlInput = "https://example.com/talk.mp4"
        viewModel.transcribeURL()
        XCTAssertEqual(viewModel.transcribingFileName, "Video")
        viewModel.cancelTranscription()
    }

    func testTranscribeURLProgressParsesDownloadPercent() async throws {
        let expectedResult = Transcription(
            fileName: "YouTube Video",
            rawTranscript: "URL transcript",
            status: .completed,
            sourceURL: "https://youtu.be/dQw4w9WgXcQ"
        )
        await mockService.configure(result: expectedResult)
        await mockService.configureURLProgress(phases: [.downloading(percent: 42)])
        await mockService.configureURLDelay(milliseconds: 200)

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.urlInput = "https://youtu.be/dQw4w9WgXcQ"
        viewModel.transcribeURL()

        try await waitUntil { self.viewModel.transcriptionProgress == 0.42 }
        let progress = try XCTUnwrap(viewModel.transcriptionProgress)
        XCTAssertEqual(progress, 0.42, accuracy: 0.0001)
    }

    func testTranscribeURLProgressTracksTranscribingPercent() async throws {
        let expectedResult = Transcription(
            fileName: "YouTube Video",
            rawTranscript: "URL transcript",
            status: .completed,
            sourceURL: "https://youtu.be/dQw4w9WgXcQ"
        )
        await mockService.configure(result: expectedResult)
        await mockService.configureURLProgress(phases: [.transcribing(percent: 42)])
        await mockService.configureURLDelay(milliseconds: 200)

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.urlInput = "https://youtu.be/dQw4w9WgXcQ"
        viewModel.transcribeURL()

        try await waitUntil { self.viewModel.transcriptionProgress == 0.42 }
        let progress = try XCTUnwrap(viewModel.transcriptionProgress)
        XCTAssertEqual(progress, 0.42, accuracy: 0.0001)
    }

    func testTranscribeURLProgressClearsPercentOnNonPercentPhase() async throws {
        let expectedResult = Transcription(
            fileName: "YouTube Video",
            rawTranscript: "URL transcript",
            status: .completed,
            sourceURL: "https://youtu.be/dQw4w9WgXcQ"
        )
        await mockService.configure(result: expectedResult)
        await mockService.configureURLProgress(phases: [
            .downloading(percent: 42),
            .converting,
        ])
        await mockService.configureURLDelay(milliseconds: 200)

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.urlInput = "https://youtu.be/dQw4w9WgXcQ"
        viewModel.transcribeURL()

        try await waitUntil { self.viewModel.progressPhase == .converting }
        XCTAssertNil(viewModel.transcriptionProgress, "Non-percent phase should clear stale progress values")
    }

    func testTranscribeURLProgressTracksPhaseHeadlineAndSourceKind() async throws {
        let expectedResult = Transcription(
            fileName: "YouTube Video",
            rawTranscript: "URL transcript",
            status: .completed,
            sourceURL: "https://youtu.be/dQw4w9WgXcQ"
        )
        await mockService.configure(result: expectedResult)
        await mockService.configureURLProgress(phases: [.converting, .transcribing(percent: 12)])
        await mockService.configureURLDelay(milliseconds: 200)

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.urlInput = "https://youtu.be/dQw4w9WgXcQ"
        viewModel.transcribeURL()

        XCTAssertEqual(viewModel.sourceKind, .youtubeURL)

        try await waitUntil { self.viewModel.progressPhase == .transcribing }
        XCTAssertEqual(viewModel.progressPhase, .transcribing)
        XCTAssertEqual(viewModel.sourceKind, .youtubeURL)
        XCTAssertEqual(viewModel.progressHeadline, "Running speech recognition")
    }

    func testApplePodcastsLinkIsValidAndRoutesToPodcastSourceKind() async throws {
        let expectedResult = Transcription(
            fileName: "Episode 42",
            rawTranscript: "Podcast transcript",
            status: .completed,
            sourceURL: "https://podcasts.apple.com/us/podcast/the-daily/id1200361736?i=1000654321987",
            sourceType: .podcast
        )
        await mockService.configure(result: expectedResult)
        await mockService.configureURLProgress(phases: [.downloading(percent: 10), .transcribing(percent: 30)])
        await mockService.configureURLDelay(milliseconds: 200)

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.urlInput = "https://podcasts.apple.com/us/podcast/the-daily/id1200361736?i=1000654321987"
        XCTAssertTrue(viewModel.isValidURL)
        viewModel.transcribeURL()

        XCTAssertEqual(viewModel.sourceKind, .podcastURL)

        try await waitUntil { self.viewModel.progressPhase == .transcribing }
        XCTAssertEqual(viewModel.sourceKind, .podcastURL)
    }

    func testSchemelessApplePodcastsLinkRoutesToPodcastSourceKind() async throws {
        // A scheme-less Apple Podcasts host must normalize to https:// and still take
        // the podcast branch (checked before the generic yt-dlp lane), reaching the
        // service with an explicit scheme rather than falling through to "Video".
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.urlInput = "podcasts.apple.com/us/podcast/the-daily/id1200361736?i=1000654321987"
        XCTAssertTrue(viewModel.isValidURL)

        viewModel.transcribeURL()
        XCTAssertEqual(viewModel.sourceKind, .podcastURL)

        try await Task.sleep(for: .milliseconds(200))
        let lastURL = await mockService.lastURLString
        XCTAssertEqual(lastURL, "https://podcasts.apple.com/us/podcast/the-daily/id1200361736?i=1000654321987")
    }

    // MARK: - Duplicate URL Detection

    func testTranscribeURLShowsExistingWhenAlreadyTranscribed() async {
        let existing = Transcription(
            fileName: "Already Done",
            rawTranscript: "Existing transcript",
            status: .completed,
            sourceURL: "https://www.youtube.com/watch?v=dQw4w9WgXcQ"
        )
        mockRepo.transcriptions = [existing]

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.urlInput = "https://youtu.be/dQw4w9WgXcQ"

        viewModel.transcribeURL()

        // Should show existing result immediately, no transcription started
        XCTAssertFalse(viewModel.isTranscribing)
        XCTAssertEqual(viewModel.currentTranscription?.id, existing.id)
        XCTAssertEqual(viewModel.currentTranscription?.rawTranscript, "Existing transcript")
        XCTAssertEqual(viewModel.urlInput, "")
        let callCount = await mockService.transcribeURLCallCount
        XCTAssertEqual(callCount, 0, "Should not call service when duplicate exists")
    }

    func testTranscribeURLIgnoresFailedDuplicates() async throws {
        let failed = Transcription(
            fileName: "Failed Video",
            status: .error,
            sourceURL: "https://youtu.be/dQw4w9WgXcQ"
        )
        mockRepo.transcriptions = [failed]

        let expectedResult = Transcription(
            fileName: "YouTube Video",
            rawTranscript: "Fresh transcript",
            status: .completed,
            sourceURL: "https://youtu.be/dQw4w9WgXcQ"
        )
        await mockService.configure(result: expectedResult)

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.urlInput = "https://youtu.be/dQw4w9WgXcQ"

        viewModel.transcribeURL()

        // Should start fresh transcription since existing one failed
        XCTAssertTrue(viewModel.isTranscribing)

        try await Task.sleep(for: .milliseconds(200))
        let finalCount = await mockService.transcribeURLCallCount
        XCTAssertEqual(finalCount, 1, "Should transcribe when only failed duplicates exist")
    }

    func testTranscribeURLMatchesDifferentURLFormats() async {
        let existing = Transcription(
            fileName: "Video",
            rawTranscript: "Transcript",
            status: .completed,
            sourceURL: "https://www.youtube.com/watch?v=awOxxHnsiv0"
        )
        mockRepo.transcriptions = [existing]

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)

        // Same video, different URL format
        viewModel.urlInput = "https://youtu.be/awOxxHnsiv0"
        viewModel.transcribeURL()

        XCTAssertFalse(viewModel.isTranscribing)
        XCTAssertEqual(viewModel.currentTranscription?.id, existing.id)
    }

    // MARK: - X (Twitter) URL support

    func testIsValidURLAcceptsXStatusURL() {
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.urlInput = "https://x.com/user/status/1234567890"
        XCTAssertTrue(viewModel.isValidURL)
    }

    func testTranscribeXURLStartsTranscription() async throws {
        let expectedResult = Transcription(
            fileName: "Video",
            rawTranscript: "X transcript",
            status: .completed,
            sourceURL: "https://x.com/user/status/1234567890"
        )
        await mockService.configure(result: expectedResult)

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.urlInput = "https://x.com/user/status/1234567890"

        viewModel.transcribeURL()

        XCTAssertTrue(viewModel.isTranscribing)
        XCTAssertEqual(viewModel.urlInput, "")
        // URL downloads reuse the .youtubeURL SourceKind (shared yt-dlp path).
        XCTAssertEqual(viewModel.sourceKind, .youtubeURL)

        try await Task.sleep(for: .milliseconds(200))

        XCTAssertFalse(viewModel.isTranscribing)
        XCTAssertEqual(viewModel.currentTranscription?.rawTranscript, "X transcript")
        let callCount = await mockService.transcribeURLCallCount
        XCTAssertEqual(callCount, 1)
    }

    func testTranscribeXURLSkipsVideoIDDedup() async throws {
        // An unrelated completed YouTube transcription must not block an X URL —
        // X URLs have no YouTube videoID, so the dedup lookup is skipped entirely.
        let existing = Transcription(
            fileName: "Already Done",
            rawTranscript: "Existing transcript",
            status: .completed,
            sourceURL: "https://www.youtube.com/watch?v=dQw4w9WgXcQ"
        )
        mockRepo.transcriptions = [existing]

        let expectedResult = Transcription(
            fileName: "Video",
            rawTranscript: "Fresh X transcript",
            status: .completed,
            sourceURL: "https://x.com/user/status/1234567890"
        )
        await mockService.configure(result: expectedResult)

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.urlInput = "https://x.com/user/status/1234567890"

        viewModel.transcribeURL()

        XCTAssertTrue(viewModel.isTranscribing)

        try await Task.sleep(for: .milliseconds(200))
        let callCount = await mockService.transcribeURLCallCount
        XCTAssertEqual(callCount, 1, "X URL should transcribe fresh, not dedup against YouTube entries")
    }

    // MARK: - Delete

    func testDeleteTranscription() {
        let t = Transcription(fileName: "test.mp3", rawTranscript: "Hello", status: .completed)
        mockRepo.transcriptions = [t]

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        XCTAssertEqual(viewModel.transcriptions.count, 1)

        viewModel.deleteTranscription(t)

        XCTAssertTrue(viewModel.transcriptions.isEmpty)
        XCTAssertTrue(mockRepo.deleteCalledWith.contains(t.id))
    }

    func testDeleteYouTubeTranscriptionRemovesStoredAudioFile() throws {
        try AppPaths.ensureDirectories()
        let audioURL = URL(fileURLWithPath: AppPaths.youtubeDownloadsDir, isDirectory: true)
            .appendingPathComponent("yt-audio-\(UUID().uuidString).m4a")
        let created = FileManager.default.createFile(atPath: audioURL.path, contents: Data("audio".utf8))
        XCTAssertTrue(created)
        defer { try? FileManager.default.removeItem(at: audioURL) }

        let t = Transcription(
            fileName: "yt",
            filePath: audioURL.path,
            rawTranscript: "Hello",
            status: .completed,
            sourceURL: "https://youtu.be/dQw4w9WgXcQ",
            sourceType: .youtube
        )
        mockRepo.transcriptions = [t]

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.deleteTranscription(t)

        XCTAssertFalse(FileManager.default.fileExists(atPath: audioURL.path))
    }

    func testPresentCompletedMeetingDeletesAudioWhenRetentionIsOff() throws {
        let suite = makeIsolatedDefaultsSuite("transcription-vm-meeting-audio-")
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(false, forKey: UserDefaultsAppRuntimePreferences.saveMeetingAudioKey)
        viewModel = TranscriptionViewModel(defaults: defaults)

        let folder = try makeTemporaryManagedMeetingFolder()
        let audioURL = folder.appendingPathComponent("meeting-playback.m4a")
        let notesURL = folder.appendingPathComponent("notes.md")
        XCTAssertTrue(FileManager.default.createFile(atPath: audioURL.path, contents: Data("audio".utf8)))
        try "notes".write(to: notesURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: folder) }

        let t = Transcription(
            fileName: "Meeting",
            filePath: audioURL.path,
            rawTranscript: "Done",
            status: .completed,
            sourceType: .meeting
        )
        mockRepo.transcriptions = [t]
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.setError(message: "Prior load warning")

        viewModel.presentCompletedTranscription(t, autoSave: true)

        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: audioURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: notesURL.path))
        XCTAssertNil(viewModel.currentTranscription?.filePath)
        XCTAssertEqual(viewModel.currentTranscription?.meetingArtifactFolderPath, folder.standardizedFileURL.path)
        XCTAssertNil(mockRepo.transcriptions.first?.filePath)
        XCTAssertEqual(mockRepo.transcriptions.first?.meetingArtifactFolderPath, folder.standardizedFileURL.path)
        XCTAssertEqual(viewModel.errorMessage, "Prior load warning")
    }

    func testPresentCompletedMeetingSurfacesUnavailableAutoSaveFolder() throws {
        let suite = makeIsolatedDefaultsSuite("transcription-vm-meeting-auto-save-")
        let defaults = UserDefaults(suiteName: suite)!
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("meeting-auto-save-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defaults.set(true, forKey: AutoSaveScope.meeting.enabledKey)
        defaults.set(AutoSaveFormat.md.rawValue, forKey: AutoSaveScope.meeting.formatKey)
        XCTAssertNotNil(AutoSaveService.storeFolder(folder, scope: .meeting, defaults: defaults))
        try FileManager.default.removeItem(at: folder)
        viewModel = TranscriptionViewModel(defaults: defaults)
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)

        let meeting = Transcription(
            fileName: "Meeting",
            rawTranscript: "Done",
            status: .completed,
            sourceType: .meeting
        )
        viewModel.presentCompletedTranscription(
            meeting,
            autoSave: true,
            runAutoPrompts: false,
            applyMeetingRetention: false
        )

        XCTAssertEqual(
            viewModel.errorMessage,
            "Meeting saved in MacParakeet, but the selected auto-save folder is unavailable. Choose another folder in Settings."
        )
    }

    func testPresentCompletedMeetingComposesExistingErrorWithUnavailableAutoSaveFolderWarning() throws {
        let suite = makeIsolatedDefaultsSuite("transcription-vm-meeting-auto-save-existing-error-")
        let defaults = UserDefaults(suiteName: suite)!
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("meeting-auto-save-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defaults.set(true, forKey: AutoSaveScope.meeting.enabledKey)
        defaults.set(AutoSaveFormat.md.rawValue, forKey: AutoSaveScope.meeting.formatKey)
        XCTAssertNotNil(AutoSaveService.storeFolder(folder, scope: .meeting, defaults: defaults))
        try FileManager.default.removeItem(at: folder)
        viewModel = TranscriptionViewModel(defaults: defaults)
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.setError(message: "Primary failure", detail: "Primary failure details")

        let meeting = Transcription(
            fileName: "Meeting",
            rawTranscript: "Done",
            status: .completed,
            sourceType: .meeting
        )
        viewModel.presentCompletedTranscription(
            meeting,
            autoSave: true,
            runAutoPrompts: false,
            applyMeetingRetention: false
        )

        let warning =
            "Meeting saved in MacParakeet, but the selected auto-save folder is unavailable. Choose another folder in Settings."
        XCTAssertEqual(viewModel.errorMessage, "Primary failure\n\n\(warning)")
        XCTAssertEqual(viewModel.errorDetail, "Primary failure details\n\n\(warning)")
    }

    func testPresentRecoveredMeetingKeepsAudioEvenWhenRetentionIsOff() throws {
        let suite = makeIsolatedDefaultsSuite("transcription-vm-meeting-recovery-")
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(false, forKey: UserDefaultsAppRuntimePreferences.saveMeetingAudioKey)
        viewModel = TranscriptionViewModel(defaults: defaults)

        let folder = try makeTemporaryManagedMeetingFolder()
        let audioURL = folder.appendingPathComponent("meeting-playback.m4a")
        XCTAssertTrue(FileManager.default.createFile(atPath: audioURL.path, contents: Data("audio".utf8)))
        defer { try? FileManager.default.removeItem(at: folder) }

        let t = Transcription(
            fileName: "Meeting",
            filePath: audioURL.path,
            rawTranscript: "Done",
            status: .completed,
            sourceType: .meeting
        )
        mockRepo.transcriptions = [t]
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)

        // The recovery present path opts out of retention: choosing Recover
        // (over Discard) is an explicit "keep this audio", so the global
        // keep-meeting-audio = off must not delete it.
        viewModel.presentCompletedTranscription(
            t,
            autoSave: true,
            runAutoPrompts: false,
            applyMeetingRetention: false
        )

        XCTAssertTrue(FileManager.default.fileExists(atPath: audioURL.path))
        XCTAssertEqual(viewModel.currentTranscription?.filePath, audioURL.path)
        XCTAssertEqual(mockRepo.transcriptions.first?.filePath, audioURL.path)
    }

    func testRepositoryDeleteFailureKeepsExternalAudioFile() throws {
        let audioURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("yt-audio-\(UUID().uuidString).m4a")
        let created = FileManager.default.createFile(atPath: audioURL.path, contents: Data("audio".utf8))
        XCTAssertTrue(created)
        defer { try? FileManager.default.removeItem(at: audioURL) }

        let t = Transcription(
            fileName: "yt",
            filePath: audioURL.path,
            rawTranscript: "Hello",
            status: .completed,
            sourceURL: "https://youtu.be/dQw4w9WgXcQ",
            sourceType: .file
        )
        mockRepo.transcriptions = [t]
        mockRepo.deleteError = NSError(domain: "repo", code: 1)

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.deleteTranscription(t)

        XCTAssertTrue(FileManager.default.fileExists(atPath: audioURL.path))
        XCTAssertEqual(viewModel.transcriptions.count, 1)
        XCTAssertNotNil(viewModel.errorMessage)
    }

    func testAssetCleanupFailureDoesNotDeleteTranscription() throws {
        try AppPaths.ensureDirectories()
        let protectedDir = URL(fileURLWithPath: AppPaths.youtubeDownloadsDir, isDirectory: true)
            .appendingPathComponent("viewmodel-protected-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: protectedDir, withIntermediateDirectories: true)
        let audioURL = protectedDir.appendingPathComponent("asset.m4a")
        let created = FileManager.default.createFile(atPath: audioURL.path, contents: Data("audio".utf8))
        XCTAssertTrue(created)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: protectedDir.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: protectedDir.path)
            try? FileManager.default.removeItem(at: protectedDir)
        }

        let t = Transcription(
            fileName: "yt",
            filePath: audioURL.path,
            rawTranscript: "Hello",
            status: .completed,
            sourceURL: "https://youtu.be/dQw4w9WgXcQ",
            sourceType: .youtube
        )
        mockRepo.transcriptions = [t]

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = t
        viewModel.deleteTranscription(t)

        XCTAssertTrue(FileManager.default.fileExists(atPath: audioURL.path))
        XCTAssertFalse(mockRepo.deleteCalledWith.contains(t.id))
        XCTAssertEqual(viewModel.transcriptions.map(\.id), [t.id])
        XCTAssertEqual(viewModel.currentTranscription?.id, t.id)
        XCTAssertNotNil(viewModel.errorMessage)
    }

    // MARK: - Playback Path Migration

    func testApplyConvertedPlaybackPathDeletesSourceAfterDBUpdate() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("macparakeet-playback-path-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sourceURL = dir.appendingPathComponent("source.webm")
        let convertedURL = dir.appendingPathComponent("source.m4a")
        XCTAssertTrue(FileManager.default.createFile(atPath: sourceURL.path, contents: Data("webm".utf8)))
        XCTAssertTrue(FileManager.default.createFile(atPath: convertedURL.path, contents: Data("m4a".utf8)))

        let transcription = Transcription(
            fileName: "Video",
            filePath: sourceURL.path,
            status: .completed,
            sourceURL: "https://youtu.be/dQw4w9WgXcQ",
            sourceType: .youtube
        )
        mockRepo.transcriptions = [transcription]

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = transcription

        try viewModel.applyConvertedPlaybackPath(
            transcriptionID: transcription.id,
            newFilePath: convertedURL.path,
            sourceFileToCleanup: sourceURL.path
        )

        XCTAssertEqual(mockRepo.updateFilePathCalls.count, 1)
        XCTAssertEqual(mockRepo.updateFilePathCalls.first?.id, transcription.id)
        XCTAssertEqual(mockRepo.updateFilePathCalls.first?.filePath, convertedURL.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sourceURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: convertedURL.path))
        XCTAssertEqual(mockRepo.transcriptions.first?.filePath, convertedURL.path)
        XCTAssertEqual(viewModel.currentTranscription?.filePath, convertedURL.path)
        XCTAssertEqual(viewModel.transcriptions.first?.filePath, convertedURL.path)
    }

    func testApplyConvertedPlaybackPathKeepsSourceWhenDBUpdateFails() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("macparakeet-playback-path-fail-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sourceURL = dir.appendingPathComponent("source.webm")
        let convertedURL = dir.appendingPathComponent("source.m4a")
        XCTAssertTrue(FileManager.default.createFile(atPath: sourceURL.path, contents: Data("webm".utf8)))
        XCTAssertTrue(FileManager.default.createFile(atPath: convertedURL.path, contents: Data("m4a".utf8)))

        let transcription = Transcription(
            fileName: "Video",
            filePath: sourceURL.path,
            status: .completed,
            sourceURL: "https://youtu.be/dQw4w9WgXcQ",
            sourceType: .youtube
        )
        mockRepo.transcriptions = [transcription]
        mockRepo.updateFilePathError = NSError(domain: "repo", code: 1)

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = transcription

        XCTAssertThrowsError(
            try viewModel.applyConvertedPlaybackPath(
                transcriptionID: transcription.id,
                newFilePath: convertedURL.path,
                sourceFileToCleanup: sourceURL.path
            ))

        XCTAssertEqual(mockRepo.updateFilePathCalls.count, 1)
        XCTAssertEqual(mockRepo.updateFilePathCalls.first?.id, transcription.id)
        XCTAssertEqual(mockRepo.updateFilePathCalls.first?.filePath, convertedURL.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sourceURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: convertedURL.path))
        XCTAssertEqual(mockRepo.transcriptions.first?.filePath, sourceURL.path)
        XCTAssertEqual(viewModel.currentTranscription?.filePath, sourceURL.path)
        XCTAssertEqual(viewModel.transcriptions.first?.filePath, sourceURL.path)
    }

    func testDeleteFailureKeepsCurrentSelection() {
        let t = Transcription(fileName: "keep.mp3", rawTranscript: "Hello", status: .completed)
        mockRepo.transcriptions = [t]
        mockRepo.deleteError = NSError(domain: "repo", code: 1)

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = t

        viewModel.deleteTranscription(t)

        XCTAssertEqual(viewModel.currentTranscription?.id, t.id)
        XCTAssertEqual(viewModel.transcriptions.count, 1)
    }

    func testDeleteCurrentTranscriptionClearsSelection() {
        let t = Transcription(fileName: "test.mp3", rawTranscript: "Hello", status: .completed)
        mockRepo.transcriptions = [t]

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = t

        viewModel.deleteTranscription(t)

        XCTAssertNil(viewModel.currentTranscription, "Deleting current transcription should clear it")
    }

    func testDeleteDoesNotClearUnrelatedCurrentTranscription() {
        let t1 = Transcription(fileName: "one.mp3", rawTranscript: "First", status: .completed)
        let t2 = Transcription(fileName: "two.mp3", rawTranscript: "Second", status: .completed)
        mockRepo.transcriptions = [t1, t2]

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = t1

        viewModel.deleteTranscription(t2)

        XCTAssertNotNil(viewModel.currentTranscription)
        XCTAssertEqual(viewModel.currentTranscription?.id, t1.id)
    }

    func testShowInputPortalClearsCurrentTranscriptionAndResetsSelection() {
        let t = Transcription(fileName: "test.mp3", rawTranscript: "Hello", status: .completed)
        viewModel.currentTranscription = t
        viewModel.selectedTab = .chat
        viewModel.hasConversations = true
        viewModel.setError(message: "Stale error")

        viewModel.showInputPortal()

        XCTAssertNil(viewModel.currentTranscription)
        XCTAssertEqual(viewModel.selectedTab, .transcript)
        XCTAssertFalse(viewModel.hasConversations)
        XCTAssertNil(viewModel.errorMessage)
    }

    func testSelectingDifferentTranscriptionResetsTabAndConversationState() {
        let first = Transcription(fileName: "first.mp3", rawTranscript: "First", status: .completed)
        let second = Transcription(fileName: "second.mp3", rawTranscript: "Second", status: .completed)

        viewModel.currentTranscription = first
        viewModel.selectedTab = .chat
        viewModel.hasConversations = true

        viewModel.presentCompletedTranscription(second, autoSave: false, runAutoPrompts: false)

        XCTAssertEqual(viewModel.currentTranscription?.id, second.id)
        XCTAssertEqual(viewModel.selectedTab, .transcript)
        XCTAssertFalse(viewModel.hasConversations)
    }

    func testQueuedCompletionRefreshesMatchingDetailWithoutSelectingDuringAnotherMeeting() {
        let id = UUID()
        let processing = Transcription(
            id: id,
            fileName: "first meeting",
            status: .processing,
            sourceType: .meeting
        )
        let completed = Transcription(
            id: id,
            fileName: "first meeting",
            rawTranscript: "Finished while another meeting was recording.",
            status: .completed,
            sourceType: .meeting
        )
        mockRepo.transcriptions = [completed]
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = processing
        viewModel.selectedTab = .chat
        viewModel.hasConversations = true

        viewModel.presentCompletedTranscription(
            completed,
            autoSave: false,
            runAutoPrompts: false,
            selectTranscription: false
        )

        XCTAssertEqual(viewModel.currentTranscription?.id, id)
        XCTAssertEqual(viewModel.currentTranscription?.status, .completed)
        XCTAssertEqual(
            viewModel.currentTranscription?.rawTranscript,
            "Finished while another meeting was recording."
        )
        XCTAssertEqual(viewModel.selectedTab, .chat)
        XCTAssertTrue(viewModel.hasConversations)
    }

    func testQueuedCompletionDoesNotReplaceUnrelatedDetailWhenSelectionIsSuppressed() {
        let displayed = Transcription(
            fileName: "displayed meeting",
            rawTranscript: "Keep this detail open.",
            status: .completed,
            sourceType: .meeting
        )
        let completed = Transcription(
            fileName: "background meeting",
            rawTranscript: "Completed in the background.",
            status: .completed,
            sourceType: .meeting
        )
        mockRepo.transcriptions = [displayed, completed]
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = displayed

        viewModel.presentCompletedTranscription(
            completed,
            autoSave: false,
            runAutoPrompts: false,
            selectTranscription: false
        )

        XCTAssertEqual(viewModel.currentTranscription?.id, displayed.id)
    }

    func testUnselectedMeetingCompletionStillExportsRefreshesAndRunsAutoPrompts() async throws {
        let suite = makeIsolatedDefaultsSuite("test.quiet-meeting-completion.")
        let defaults = UserDefaults(suiteName: suite)!
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("quiet-meeting-export-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        defaults.set(true, forKey: AutoSaveScope.meeting.enabledKey)
        defaults.set(AutoSaveFormat.txt.rawValue, forKey: AutoSaveScope.meeting.formatKey)
        XCTAssertNotNil(AutoSaveService.storeFolder(folder, scope: .meeting, defaults: defaults))
        viewModel = TranscriptionViewModel(defaults: defaults)
        let displayed = Transcription(fileName: "Displayed", rawTranscript: "Keep open", status: .completed)
        let completed = Transcription(
            fileName: "Background meeting",
            rawTranscript: "Background meeting transcript",
            status: .completed,
            sourceType: .meeting
        )
        var processing = completed
        processing.status = .processing
        processing.rawTranscript = nil
        mockRepo.transcriptions = [displayed, processing]
        let existingResult = PromptResult(
            transcriptionId: displayed.id,
            promptName: "Summary",
            promptContent: "Summarize",
            content: "Existing displayed result"
        )
        mockPromptResultRepo.promptResults = [existingResult]
        let llm = MockLLMService()
        llm.streamTokens = ["Background result"]
        let promptRepo = MockPromptRepository()
        promptRepo.prompts = [
            Prompt(name: "Summary", content: "Summarize", isAutoRun: true, sortOrder: 0)
        ]
        let results = PromptResultsViewModel()
        results.configure(llmService: llm, promptRepo: promptRepo, promptResultRepo: mockPromptResultRepo)
        results.loadPromptResults(transcriptionId: displayed.id)
        viewModel.configure(
            transcriptionService: mockService,
            transcriptionRepo: mockRepo,
            llmService: llm,
            promptResultRepo: mockPromptResultRepo,
            promptResultsViewModel: results
        )
        XCTAssertEqual(viewModel.transcriptions.first { $0.id == completed.id }?.status, .processing)
        viewModel.currentTranscription = displayed
        viewModel.selectedTab = .result(id: existingResult.id)
        let exportURL = AutoSaveService(defaults: defaults)
            .buildFileURL(for: completed, format: .txt, in: folder)

        // The queue's durable completion arrives after the initial library load.
        mockRepo.transcriptions = [displayed, completed]
        viewModel.presentCompletedTranscription(
            completed,
            autoSave: true,
            runAutoPrompts: true,
            applyMeetingRetention: false,
            selectTranscription: false
        )
        try await waitUntil { !results.pendingGenerations.contains { $0.state.isActive } }

        XCTAssertEqual(viewModel.currentTranscription?.id, displayed.id)
        XCTAssertEqual(viewModel.selectedTab, .result(id: existingResult.id))
        XCTAssertEqual(results.promptResults.map(\.id), [existingResult.id])
        XCTAssertTrue(viewModel.transcriptions.contains { $0.id == completed.id && $0.status == .completed })
        XCTAssertTrue(try String(contentsOf: exportURL, encoding: .utf8).contains("Background meeting transcript"))
        XCTAssertEqual(
            try mockPromptResultRepo.fetchAll(transcriptionId: completed.id).map(\.content),
            ["Background result"]
        )
    }

    func testQueuedFailureRefreshesMatchingProcessingDetailInPlace() {
        let id = UUID()
        let processing = Transcription(
            id: id,
            fileName: "failed meeting",
            status: .processing,
            sourceType: .meeting
        )
        let failed = Transcription(
            id: id,
            fileName: "failed meeting",
            status: .error,
            errorMessage: "Speech model failed",
            sourceType: .meeting
        )
        mockRepo.transcriptions = [failed]
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = processing
        viewModel.selectedTab = .chat

        viewModel.refreshCurrentTranscriptionIfMatching(id: id)

        XCTAssertEqual(viewModel.currentTranscription?.status, .error)
        XCTAssertEqual(viewModel.currentTranscription?.errorMessage, "Speech model failed")
        XCTAssertEqual(viewModel.selectedTab, .chat)
    }

    func testQueuedFailureDoesNotRefreshUnrelatedDetail() {
        let displayed = Transcription(
            fileName: "displayed meeting",
            rawTranscript: "Keep this detail open.",
            status: .completed,
            sourceType: .meeting
        )
        let failed = Transcription(
            fileName: "failed meeting",
            status: .error,
            sourceType: .meeting
        )
        mockRepo.transcriptions = [displayed, failed]
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = displayed

        viewModel.refreshCurrentTranscriptionIfMatching(id: failed.id)

        XCTAssertEqual(viewModel.currentTranscription?.id, displayed.id)
    }

    func testRefreshingSameTranscriptionDoesNotResetSelectedTab() {
        let id = UUID()
        let first = Transcription(id: id, fileName: "first.mp3", rawTranscript: "First", status: .completed)
        let refreshed = Transcription(id: id, fileName: "renamed.mp3", rawTranscript: "First", status: .completed)

        viewModel.currentTranscription = first
        viewModel.selectedTab = .chat
        viewModel.hasConversations = true

        viewModel.currentTranscription = refreshed

        XCTAssertEqual(viewModel.currentTranscription?.fileName, "renamed.mp3")
        XCTAssertEqual(viewModel.selectedTab, .chat)
        XCTAssertTrue(viewModel.hasConversations)
    }

    // MARK: - File Drop

    func testHandleFileDropReturnsFalseWhenAlreadyTranscribing() {
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.isTranscribing = true
        let handled = viewModel.handleFileDrop(providers: [])
        XCTAssertFalse(handled)
    }

    func testHandleFileDropSkipsUnsupportedAndUsesSupportedProvider() async throws {
        let expectedResult = Transcription(
            fileName: "clip.wav",
            rawTranscript: "Dropped transcript",
            status: .completed
        )
        await mockService.configure(result: expectedResult)
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)

        let tempDir = FileManager.default.temporaryDirectory
        let unsupportedURL = tempDir.appendingPathComponent("drop-\(UUID().uuidString).txt")
        let supportedURL = tempDir.appendingPathComponent("drop-\(UUID().uuidString).wav")
        try "text".write(to: unsupportedURL, atomically: true, encoding: .utf8)
        try Data([0, 1, 2]).write(to: supportedURL)
        defer {
            try? FileManager.default.removeItem(at: unsupportedURL)
            try? FileManager.default.removeItem(at: supportedURL)
        }

        let unsupportedProvider = try XCTUnwrap(NSItemProvider(contentsOf: unsupportedURL))
        let supportedProvider = try XCTUnwrap(NSItemProvider(contentsOf: supportedURL))

        var accepted = false
        let handled = viewModel.handleFileDrop(
            providers: [unsupportedProvider, supportedProvider],
            onAccepted: { accepted = true }
        )
        XCTAssertTrue(handled)

        try await Task.sleep(for: .milliseconds(300))

        let callCount = await mockService.transcribeCallCount
        let lastFileURL = await mockService.lastFileURL
        XCTAssertEqual(callCount, 1)
        XCTAssertEqual(lastFileURL?.pathExtension.lowercased(), "wav")
        XCTAssertTrue(accepted)
        XCTAssertNil(viewModel.errorMessage)
    }

    // MARK: - Load

    func testLoadTranscriptionsRefreshesFromRepo() {
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        XCTAssertTrue(viewModel.transcriptions.isEmpty)

        // Add transcription to repo after configure
        let t = Transcription(fileName: "new.mp3", rawTranscript: "New", status: .completed)
        mockRepo.transcriptions = [t]

        viewModel.loadTranscriptions()

        XCTAssertEqual(viewModel.transcriptions.count, 1)
        XCTAssertEqual(viewModel.transcriptions[0].fileName, "new.mp3")
    }

    // MARK: - Unconfigured

    func testTranscribeFileBeforeConfigureIsNoOp() {
        let url = URL(fileURLWithPath: "/tmp/audio.mp3")
        viewModel.transcribeFile(url: url)

        // Should not crash and should surface missing configuration
        XCTAssertFalse(viewModel.isTranscribing)
        XCTAssertEqual(viewModel.errorMessage, "Transcription services are unavailable. Please try again.")
    }

    func testLoadTranscriptionsBeforeConfigureIsNoOp() {
        viewModel.loadTranscriptions()
        XCTAssertTrue(viewModel.transcriptions.isEmpty)
        XCTAssertEqual(viewModel.errorMessage, "Transcription services are unavailable. Please try again.")
    }

    // MARK: - Initial State

    func testInitialState() {
        XCTAssertTrue(viewModel.transcriptions.isEmpty)
        XCTAssertNil(viewModel.currentTranscription)
        XCTAssertFalse(viewModel.isTranscribing)
        XCTAssertEqual(viewModel.progress, "")
        XCTAssertNil(viewModel.errorMessage)
        XCTAssertFalse(viewModel.isDragging)
    }

    // MARK: - LLM Integration

    func testLLMAvailableReflectsConfigState() {
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        XCTAssertFalse(viewModel.llmAvailable, "No LLM service = not available")

        let llm = MockLLMService()
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo, llmService: llm)
        XCTAssertTrue(viewModel.llmAvailable, "With LLM service = available")
    }

    func testUpdateLLMAvailability() {
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        XCTAssertFalse(viewModel.llmAvailable)

        let llm = MockLLMService()
        viewModel.updateLLMAvailability(true, llmService: llm)
        XCTAssertTrue(viewModel.llmAvailable)
    }

    // MARK: - Transcript Editing

    func testUpdateCurrentTranscriptTextStoresEditedTextAsCleanTranscript() throws {
        let t = Transcription(fileName: "test.mp3", rawTranscript: "Original transcript", status: .completed)
        mockRepo.transcriptions = [t]

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = t

        let saved = viewModel.updateCurrentTranscriptText(to: " Corrected transcript ")

        XCTAssertTrue(saved)
        XCTAssertEqual(viewModel.currentTranscription?.rawTranscript, "Original transcript")
        XCTAssertEqual(viewModel.currentTranscription?.cleanTranscript, "Corrected transcript")
        XCTAssertEqual(viewModel.currentTranscription?.isTranscriptEdited, true)
        let persisted = try XCTUnwrap(mockRepo.fetch(id: t.id))
        XCTAssertEqual(persisted.rawTranscript, "Original transcript")
        XCTAssertEqual(persisted.cleanTranscript, "Corrected transcript")
        XCTAssertTrue(persisted.isTranscriptEdited)
    }

    func testUpdateCurrentTranscriptTextRejectsEmptyText() {
        let t = Transcription(fileName: "test.mp3", rawTranscript: "Original transcript", status: .completed)
        mockRepo.transcriptions = [t]

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = t

        let saved = viewModel.updateCurrentTranscriptText(to: "   ")

        XCTAssertFalse(saved)
        XCTAssertNil(viewModel.currentTranscription?.cleanTranscript)
    }

    func testUpdateCurrentTranscriptTextRejectsTimedCorrectionProjection() {
        let words = [
            WordTimestamp(word: "Original", startMs: 0, endMs: 400, confidence: 0.99),
            WordTimestamp(word: "words", startMs: 450, endMs: 800, confidence: 0.98),
        ]
        let segment = TranscriptSegmentRecord(
            startMs: 0,
            endMs: 800,
            speakerId: nil,
            speakerLabel: "Unassigned",
            text: "Corrected line",
            wordRange: .init(startIndex: 0, endIndexExclusive: 2),
            isTextEdited: true
        )
        let transcription = Transcription(
            fileName: "timed.mp3",
            rawTranscript: "Original words",
            cleanTranscript: "Corrected line",
            wordTimestamps: words,
            transcriptSegments: [segment],
            status: .completed
        )
        mockRepo.transcriptions = [transcription]
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = transcription

        XCTAssertFalse(viewModel.updateCurrentTranscriptText(to: "Competing whole-text edit"))
        XCTAssertEqual(viewModel.currentTranscription?.cleanTranscript, "Corrected line")
        XCTAssertFalse(viewModel.currentTranscription?.isTranscriptEdited ?? true)
        XCTAssertEqual(try? mockRepo.fetch(id: transcription.id)?.cleanTranscript, "Corrected line")
    }

    func testUpdateCurrentTranscriptTextAllowsExistingLegacyTimedEdit() {
        let transcription = Transcription(
            fileName: "legacy-timed.mp3",
            rawTranscript: "Original words",
            cleanTranscript: "Earlier whole-text edit",
            wordTimestamps: [
                WordTimestamp(word: "Original", startMs: 0, endMs: 400, confidence: 0.99),
                WordTimestamp(word: "words", startMs: 450, endMs: 800, confidence: 0.98),
            ],
            status: .completed,
            isTranscriptEdited: true
        )
        mockRepo.transcriptions = [transcription]
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = transcription

        XCTAssertTrue(viewModel.updateCurrentTranscriptText(to: "Updated legacy edit"))
        XCTAssertEqual(viewModel.currentTranscription?.cleanTranscript, "Updated legacy edit")
        XCTAssertTrue(viewModel.currentTranscription?.isTranscriptEdited ?? false)
    }

    func testUpdateCurrentTranscriptTextKeepsStateWhenSaveFails() {
        let t = Transcription(fileName: "test.mp3", rawTranscript: "Original transcript", status: .completed)
        mockRepo.transcriptions = [t]
        mockRepo.saveError = NSError(domain: "repo", code: 1)

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = t

        let saved = viewModel.updateCurrentTranscriptText(to: "Corrected transcript")

        XCTAssertFalse(saved)
        XCTAssertEqual(viewModel.currentTranscription?.rawTranscript, "Original transcript")
        XCTAssertNil(viewModel.currentTranscription?.cleanTranscript)
    }

    func testUpdateCurrentTranscriptTextFailsWithoutConfiguredRepository() {
        let t = Transcription(fileName: "test.mp3", rawTranscript: "Original transcript", status: .completed)
        viewModel.currentTranscription = t

        let saved = viewModel.updateCurrentTranscriptText(to: "Corrected transcript")

        XCTAssertFalse(saved)
        XCTAssertEqual(viewModel.currentTranscription?.rawTranscript, "Original transcript")
        XCTAssertNil(viewModel.currentTranscription?.cleanTranscript)
    }

    func testRevertCurrentTranscriptToOriginalClearsCleanTranscript() throws {
        let t = Transcription(
            fileName: "test.mp3",
            rawTranscript: "Original transcript",
            cleanTranscript: "Corrected transcript",
            status: .completed,
            isTranscriptEdited: true
        )
        mockRepo.transcriptions = [t]

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = t

        let reverted = viewModel.revertCurrentTranscriptToOriginal()

        XCTAssertTrue(reverted)
        XCTAssertNil(viewModel.currentTranscription?.cleanTranscript)
        XCTAssertEqual(viewModel.currentTranscription?.isTranscriptEdited, false)
        let persisted = try XCTUnwrap(mockRepo.fetch(id: t.id))
        XCTAssertNil(persisted.cleanTranscript)
        XCTAssertFalse(persisted.isTranscriptEdited)
    }

    func testRevertCurrentTranscriptToOriginalKeepsStateWhenSaveFails() {
        let t = Transcription(
            fileName: "test.mp3",
            rawTranscript: "Original transcript",
            cleanTranscript: "Corrected transcript",
            status: .completed,
            isTranscriptEdited: true
        )
        mockRepo.transcriptions = [t]
        mockRepo.saveError = NSError(domain: "repo", code: 1)

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = t

        let reverted = viewModel.revertCurrentTranscriptToOriginal()

        XCTAssertFalse(reverted)
        XCTAssertEqual(viewModel.currentTranscription?.cleanTranscript, "Corrected transcript")
        XCTAssertEqual(viewModel.currentTranscription?.isTranscriptEdited, true)
    }

    func testRevertCurrentTranscriptToOriginalFailsWithoutConfiguredRepository() {
        let t = Transcription(
            fileName: "test.mp3",
            rawTranscript: "Original transcript",
            cleanTranscript: "Corrected transcript",
            status: .completed,
            isTranscriptEdited: true
        )
        viewModel.currentTranscription = t

        let reverted = viewModel.revertCurrentTranscriptToOriginal()

        XCTAssertFalse(reverted)
        XCTAssertEqual(viewModel.currentTranscription?.cleanTranscript, "Corrected transcript")
        XCTAssertEqual(viewModel.currentTranscription?.isTranscriptEdited, true)
    }

    // MARK: - Saved Meeting Notes

    func testUpdateCurrentMeetingNotesPersistsAndSynchronizesDetailAndList() async throws {
        let artifactStore = RecordingMeetingArtifactStore()
        viewModel = TranscriptionViewModel(meetingArtifactStore: artifactStore)
        let oldUpdatedAt = Date(timeIntervalSince1970: 1_000)
        let meeting = Transcription(
            fileName: "Design Review",
            status: .completed,
            sourceType: .meeting,
            updatedAt: oldUpdatedAt
        )
        let result = PromptResult(
            transcriptionId: meeting.id,
            promptName: "Summary",
            promptContent: "Summarize",
            content: "Ship it."
        )
        mockRepo.transcriptions = [meeting]
        mockPromptResultRepo.promptResults = [result]
        viewModel.configure(
            transcriptionService: mockService,
            transcriptionRepo: mockRepo,
            promptResultRepo: mockPromptResultRepo
        )
        viewModel.currentTranscription = meeting

        let saved = await viewModel.updateCurrentMeetingNotes(to: "  Decision: ship it.  ")

        XCTAssertTrue(saved)
        XCTAssertEqual(viewModel.currentTranscription?.userNotes, "  Decision: ship it.  ")
        XCTAssertEqual(viewModel.transcriptions.first?.userNotes, "  Decision: ship it.  ")
        XCTAssertGreaterThan(try XCTUnwrap(viewModel.currentTranscription?.updatedAt), oldUpdatedAt)
        XCTAssertEqual(try XCTUnwrap(mockRepo.fetch(id: meeting.id)).userNotes, "  Decision: ship it.  ")

        try await waitUntilAsync { await artifactStore.materializeCallCount == 1 }
        let calls = await artifactStore.materializeCalls
        let call = try XCTUnwrap(calls.first)
        XCTAssertEqual(call.transcription.userNotes, "  Decision: ship it.  ")
        XCTAssertEqual(call.promptResults.map(\.id), [result.id])
    }

    func testUpdateCurrentMeetingNotesNormalizesWhitespaceOnlyToNil() async throws {
        let meeting = Transcription(
            fileName: "Design Review",
            status: .completed,
            sourceType: .meeting,
            userNotes: "Old note"
        )
        mockRepo.transcriptions = [meeting]
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = meeting

        let saved = await viewModel.updateCurrentMeetingNotes(to: " \n\t ")
        XCTAssertTrue(saved)
        XCTAssertNil(viewModel.currentTranscription?.userNotes)
        XCTAssertNil(viewModel.transcriptions.first?.userNotes)
        XCTAssertNil(try XCTUnwrap(mockRepo.fetch(id: meeting.id)).userNotes)
    }

    func testUpdateCurrentMeetingNotesRejectsNonMeeting() async throws {
        let transcription = Transcription(
            fileName: "interview.m4a",
            status: .completed,
            sourceType: .file,
            userNotes: "Keep me"
        )
        mockRepo.transcriptions = [transcription]
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = transcription

        let saved = await viewModel.updateCurrentMeetingNotes(to: "Not allowed")
        XCTAssertFalse(saved)
        XCTAssertEqual(try XCTUnwrap(mockRepo.fetch(id: transcription.id)).userNotes, "Keep me")
    }

    func testUpdateCurrentMeetingNotesKeepsCommittedStateWhenPersistenceFails() async {
        let meeting = Transcription(
            fileName: "Design Review",
            status: .completed,
            sourceType: .meeting,
            userNotes: "Original"
        )
        mockRepo.transcriptions = [meeting]
        mockRepo.saveError = NSError(domain: "repo", code: 1)
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = meeting

        let saved = await viewModel.updateCurrentMeetingNotes(to: "Draft")
        XCTAssertFalse(saved)
        XCTAssertEqual(viewModel.currentTranscription?.userNotes, "Original")
        XCTAssertEqual(viewModel.transcriptions.first?.userNotes, "Original")
        XCTAssertNotNil(viewModel.errorMessage)
    }

    func testUpdateCurrentMeetingNotesDoesNotReportSuccessWhenRowIsMissing() async {
        let meeting = Transcription(
            fileName: "Deleted Meeting",
            status: .completed,
            sourceType: .meeting
        )
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = meeting

        let saved = await viewModel.updateCurrentMeetingNotes(to: "Cannot be saved")

        XCTAssertFalse(saved)
        XCTAssertNil(viewModel.currentTranscription?.userNotes)
        XCTAssertNotNil(viewModel.errorMessage)
    }

    func testDeletedMeetingDraftDoesNotBlockQuit() async throws {
        let meeting = Transcription(
            fileName: "Deleted through another process",
            status: .completed,
            sourceType: .meeting,
            userNotes: "Original"
        )
        mockRepo.transcriptions = [meeting]
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        let notesViewModel = try XCTUnwrap(viewModel)
        let coordinator = SavedMeetingNotesCoordinator()
        let editor = coordinator.editor(
            meetingID: meeting.id,
            text: meeting.userNotes,
            isMeetingDeleted: {
                try await notesViewModel.isMeetingDeleted(id: meeting.id)
            }
        ) { text in
            await notesViewModel.updateMeetingNotes(for: meeting, to: text)
        }
        editor.textBinding.wrappedValue = "Pending notes"
        editor.cancelPendingSave()
        // No coordinator notification: this models deletion through the CLI.
        XCTAssertTrue(try mockRepo.delete(id: meeting.id))
        let replied = expectation(description: "Quit allowed after confirmed deletion")

        XCTAssertTrue(coordinator.prepareToQuit { saved in
            XCTAssertTrue(saved)
            replied.fulfill()
        })
        await fulfillment(of: [replied], timeout: 1)

        XCTAssertFalse(coordinator.hasUnsavedChanges)
        XCTAssertEqual(editor.saveState, .deleted)
        XCTAssertNil(try mockRepo.fetch(id: meeting.id))
    }

    func testMeetingNotesReadFailureKeepsQuitBlockedUntilDeletionCanBeConfirmed() async throws {
        let meeting = Transcription(
            fileName: "Unreadable meeting",
            status: .completed,
            sourceType: .meeting,
            userNotes: "Original"
        )
        mockRepo.transcriptions = [meeting]
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        let notesViewModel = try XCTUnwrap(viewModel)
        let coordinator = SavedMeetingNotesCoordinator()
        let editor = coordinator.editor(
            meetingID: meeting.id,
            text: meeting.userNotes,
            isMeetingDeleted: {
                try await notesViewModel.isMeetingDeleted(id: meeting.id)
            }
        ) { text in
            await notesViewModel.updateMeetingNotes(for: meeting, to: text)
        }
        editor.textBinding.wrappedValue = "Do not discard on an I/O error"
        editor.cancelPendingSave()
        XCTAssertTrue(try mockRepo.delete(id: meeting.id))
        mockRepo.fetchError = NSError(domain: "database-read", code: 1)
        let blocked = expectation(description: "Quit remains blocked after failed DB read")

        XCTAssertTrue(coordinator.prepareToQuit { saved in
            XCTAssertFalse(saved)
            blocked.fulfill()
        })
        await fulfillment(of: [blocked], timeout: 1)
        XCTAssertTrue(coordinator.hasUnsavedChanges)
        XCTAssertEqual(editor.text, "Do not discard on an I/O error")
        XCTAssertEqual(editor.saveState, .failed)

        mockRepo.fetchError = nil
        let retried = expectation(description: "Quit allowed when deletion can be confirmed")
        XCTAssertTrue(coordinator.prepareToQuit { saved in
            XCTAssertTrue(saved)
            retried.fulfill()
        })
        await fulfillment(of: [retried], timeout: 1)
        XCTAssertFalse(coordinator.hasUnsavedChanges)
        XCTAssertEqual(editor.saveState, .deleted)
    }

    func testNotesAutosavePreservesUnrelatedErrorAndDiagnostic() async throws {
        let meeting = Transcription(fileName: "Meeting", sourceType: .meeting)
        mockRepo.transcriptions = [meeting]
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = meeting
        viewModel.setError(message: "Could not export audio", detail: "Folder permission was revoked")
        let saved = expectation(description: "Debounced notes saved")
        let notesViewModel = try XCTUnwrap(viewModel)
        let editor = SavedMeetingNotesViewModel(waitForDebounce: { _ in })
        editor.configure(meetingID: meeting.id, text: nil) { text in
            let result = await notesViewModel.updateMeetingNotes(for: meeting, to: text)
            saved.fulfill()
            return result
        }
        editor.textBinding.wrappedValue = "Autosaved draft"
        await fulfillment(of: [saved], timeout: 2)
        XCTAssertEqual(try mockRepo.fetch(id: meeting.id)?.userNotes, "Autosaved draft")
        XCTAssertEqual(viewModel.errorMessage, "Could not export audio")
        XCTAssertEqual(viewModel.errorDetail, "Folder permission was revoked")
    }

    func testNotesRetryClearsOnlyItsOwnErrorBanner() async throws {
        let meeting = Transcription(fileName: "Meeting", sourceType: .meeting)
        mockRepo.transcriptions = [meeting]
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = meeting
        mockRepo.saveError = NSError(domain: "notes-write", code: 1)
        let failed = await viewModel.updateCurrentMeetingNotes(to: "Draft")
        XCTAssertFalse(failed)
        XCTAssertNotNil(viewModel.errorMessage)
        mockRepo.saveError = nil
        let retried = await viewModel.updateCurrentMeetingNotes(to: "Draft")
        XCTAssertTrue(retried)
        XCTAssertNil(viewModel.errorMessage)

        mockRepo.saveError = NSError(domain: "notes-write", code: 1)
        _ = await viewModel.updateCurrentMeetingNotes(to: "Next draft")
        let repeatedHeadline = try XCTUnwrap(viewModel.errorMessage)
        // A later feature may publish even an identical headline. Ownership,
        // not string equality, determines whether autosave may clear it.
        viewModel.setError(message: repeatedHeadline, detail: "Another feature's diagnostic")
        mockRepo.saveError = nil
        _ = await viewModel.updateCurrentMeetingNotes(to: "Next draft")
        XCTAssertEqual(viewModel.errorMessage, repeatedHeadline)
        XCTAssertEqual(viewModel.errorDetail, "Another feature's diagnostic")
    }

    func testArtifactRetryDoesNotSuppressOverlappingNotesWriteFailure() async throws {
        let meeting = Transcription(fileName: "Meeting", sourceType: .meeting, userNotes: "Original")
        mockRepo.transcriptions = [meeting]
        viewModel = TranscriptionViewModel(meetingArtifactStore: RecordingMeetingArtifactStore(shouldFail: true))
        viewModel.configure(
            transcriptionService: mockService, transcriptionRepo: mockRepo, promptResultRepo: mockPromptResultRepo
        )
        viewModel.currentTranscription = meeting
        let firstSaved = await viewModel.updateCurrentMeetingNotes(to: "Original")
        XCTAssertTrue(firstSaved)
        XCTAssertNotNil(
            viewModel.meetingNotesArtifactWarning, "Expose the actual artifact Retry button before editing again")
        let writeStarted = expectation(description: "Database write held")
        let releaseWrite = DispatchSemaphore(value: 0)
        defer { releaseWrite.signal() }
        mockRepo.userNotesUpdateHandler = {
            writeStarted.fulfill()
            guard releaseWrite.wait(timeout: .now() + 3) == .success else {
                throw NSError(domain: "test-write-timeout", code: 1)
            }
            throw NSError(domain: "notes-write", code: 1)
        }
        let notesViewModel = try XCTUnwrap(viewModel)
        let editor = SavedMeetingNotesViewModel()
        editor.configure(meetingID: meeting.id, text: meeting.userNotes) { text in
            await notesViewModel.updateMeetingNotes(for: meeting, to: text)
        }
        editor.textBinding.wrappedValue = "Unsaved draft"
        editor.cancelPendingSave()
        let saveTask = Task { @MainActor in await editor.flush() }
        await fulfillment(of: [writeStarted], timeout: 2)
        let retryEntered = expectation(description: "Artifact retry enqueued on main actor")
        let retryTask = Task { @MainActor in
            retryEntered.fulfill()
            await notesViewModel.retryCurrentMeetingNotesArtifactRefresh()
        }
        await fulfillment(of: [retryEntered], timeout: 2)
        releaseWrite.signal()
        let saved = await saveTask.value
        await retryTask.value
        XCTAssertFalse(saved)
        XCTAssertEqual(editor.saveState, .failed)
        XCTAssertEqual(editor.text, "Unsaved draft")
        XCTAssertTrue(editor.hasUnsavedChanges)
        XCTAssertEqual(try mockRepo.fetch(id: meeting.id)?.userNotes, "Original")
        XCTAssertTrue(viewModel.errorMessage?.hasPrefix("Failed to save meeting notes:") == true)
    }

    func testUpdateCurrentMeetingNotesSucceedsWhenReadBackFailsAfterCommit() async throws {
        let meeting = Transcription(
            fileName: "Design Review",
            status: .completed,
            sourceType: .meeting
        )
        mockRepo.transcriptions = [meeting]
        mockRepo.userNotesReadBackError = NSError(domain: "repo-read", code: 1)
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = meeting

        let saved = await viewModel.updateCurrentMeetingNotes(to: "Committed note")

        XCTAssertTrue(saved)
        XCTAssertEqual(viewModel.currentTranscription?.userNotes, "Committed note")
        XCTAssertEqual(viewModel.transcriptions.first?.userNotes, "Committed note")
        XCTAssertEqual(try XCTUnwrap(mockRepo.fetch(id: meeting.id)).userNotes, "Committed note")
        XCTAssertNil(viewModel.errorMessage)
    }

    func testRetranscribeDeletedDuringServiceDoesNotPublishCompletion() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let original = Transcription(fileName: "Deleted meeting", filePath: file.path, sourceType: .meeting)
        mockRepo.transcriptions = [original]
        await mockService.configure(
            result: Transcription(fileName: "Stale", rawTranscript: "New transcript", status: .completed))
        let started = expectation(description: "Service suspended")
        let (release, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        await mockService.setTranscribeHook {
            started.fulfill()
            for await _ in release { break }
        }
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.retranscribe(original)
        await fulfillment(of: [started], timeout: 2)
        XCTAssertTrue(try mockRepo.delete(id: original.id))
        continuation.yield(())
        try await waitUntil { !self.viewModel.isTranscribing }
        XCTAssertNil(try mockRepo.fetch(id: original.id))
        XCTAssertNotEqual(viewModel.currentTranscription?.rawTranscript, "New transcript")
        XCTAssertNotNil(viewModel.errorMessage)
    }

    func testCommittedNotesReadFailurePreservesCurrentMetadataAndExistingArtifacts() async throws {
        let store = RecordingMeetingArtifactStore()
        viewModel = TranscriptionViewModel(meetingArtifactStore: store)
        let captured = Transcription(fileName: "Old name", status: .completed, sourceType: .meeting)
        var current = captured
        current.fileName = "Renamed after opening notes"
        current.isFavorite = true
        current.meetingTypeId = UUID()
        current.updatedAt = Date.distantFuture
        mockRepo.transcriptions = [current]
        mockRepo.userNotesReadBackError = NSError(domain: "repo-read", code: 1)
        viewModel.configure(
            transcriptionService: mockService, transcriptionRepo: mockRepo,
            promptResultRepo: MockPromptResultRepository())
        viewModel.currentTranscription = current
        let saved = await viewModel.updateMeetingNotes(for: captured, to: "Committed notes")
        XCTAssertTrue(saved)
        for row in [try XCTUnwrap(viewModel.currentTranscription), try XCTUnwrap(viewModel.transcriptions.first)] {
            XCTAssertEqual(row.fileName, current.fileName)
            XCTAssertTrue(row.isFavorite)
            XCTAssertEqual(row.meetingTypeId, current.meetingTypeId)
            XCTAssertEqual(row.updatedAt, .distantFuture)
            XCTAssertEqual(row.userNotes, "Committed notes")
        }
        let snapshots = await store.materializeCalls
        XCTAssertTrue(snapshots.isEmpty)
        XCTAssertNotNil(viewModel.meetingNotesArtifactWarning)
    }

    func testQueuedBackgroundAutosaveDoesNotSuppressVisibleMeetingFailure() async throws {
        let visible = Transcription(fileName: "Visible", sourceType: .meeting)
        let background = Transcription(fileName: "Background", sourceType: .meeting)
        mockRepo.transcriptions = [visible, background]
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = visible
        let writeStarted = expectation(description: "Visible write suspended")
        let backgroundQueued = expectation(description: "Background save enqueued")
        let releaseWrite = DispatchSemaphore(value: 0)
        mockRepo.userNotesUpdateHandler = {
            writeStarted.fulfill()
            _ = releaseWrite.wait(timeout: .now() + 5)
            throw NSError(domain: "visible-write", code: 1)
        }
        let subject = try XCTUnwrap(viewModel)
        let visibleTask = Task { await subject.updateMeetingNotes(for: visible, to: "Unsaved") }
        await fulfillment(of: [writeStarted], timeout: 2)
        let backgroundTask = Task {
            backgroundQueued.fulfill()
            return await subject.updateMeetingNotes(for: background, to: "Saved background")
        }
        await fulfillment(of: [backgroundQueued], timeout: 2)
        mockRepo.userNotesUpdateHandler = nil
        releaseWrite.signal()
        let visibleSaved = await visibleTask.value
        let backgroundSaved = await backgroundTask.value
        XCTAssertFalse(visibleSaved)
        XCTAssertTrue(backgroundSaved)
        XCTAssertTrue(viewModel.errorMessage?.hasPrefix("Failed to save meeting notes:") == true)
        XCTAssertNil(try mockRepo.fetch(id: visible.id)?.userNotes)
        XCTAssertEqual(try mockRepo.fetch(id: background.id)?.userNotes, "Saved background")
    }

    func testSwitchingMeetingsClearsOwnedNotesBannerAndPreservesFailedDraft() async throws {
        let previous = Transcription(fileName: "Previous", sourceType: .meeting)
        let next = Transcription(fileName: "Next", sourceType: .meeting)
        mockRepo.transcriptions = [previous, next]
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = previous
        let subject = try XCTUnwrap(viewModel)
        let coordinator = SavedMeetingNotesCoordinator()
        let editor = coordinator.editor(meetingID: previous.id, text: nil) { text in
            await subject.updateMeetingNotes(for: previous, to: text)
        }
        editor.textBinding.wrappedValue = "Unsaved previous draft"
        editor.cancelPendingSave()
        mockRepo.saveError = NSError(domain: "notes-write", code: 1)
        let savedPrevious = await editor.flush()
        XCTAssertFalse(savedPrevious)
        XCTAssertNotNil(viewModel.errorMessage)

        viewModel.currentTranscription = next

        XCTAssertNil(viewModel.errorMessage)
        XCTAssertNil(viewModel.errorDetail)
        XCTAssertEqual(editor.saveState, .failed)
        XCTAssertEqual(editor.text, "Unsaved previous draft")
        XCTAssertTrue(editor.hasUnsavedChanges)
        XCTAssertTrue(coordinator.hasUnsavedChanges)
        mockRepo.saveError = nil
        let savedNext = await viewModel.updateMeetingNotes(for: next, to: "Saved next draft")
        XCTAssertTrue(savedNext)
        XCTAssertNil(viewModel.errorMessage)
        viewModel.currentTranscription = previous
        let reopened = coordinator.editor(meetingID: previous.id, text: nil) { _ in
            XCTFail("The retained editor must keep its original persistence closure")
            return false
        }
        XCTAssertTrue(reopened === editor)
        XCTAssertEqual(reopened.saveState, .failed)
        XCTAssertTrue(reopened.hasUnsavedChanges)
    }

    func testUpdatingSameMeetingMetadataKeepsOwnedNotesBanner() async throws {
        var meeting = Transcription(fileName: "Meeting", sourceType: .meeting)
        mockRepo.transcriptions = [meeting]
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = meeting
        mockRepo.saveError = NSError(domain: "notes-write", code: 1)
        let saved = await viewModel.updateMeetingNotes(for: meeting, to: "Unsaved draft")
        XCTAssertFalse(saved)
        let failureMessage = try XCTUnwrap(viewModel.errorMessage)

        meeting.fileName = "Updated metadata for same meeting"
        meeting.userNotes = "Previously persisted notes"
        viewModel.currentTranscription = meeting

        XCTAssertEqual(viewModel.errorMessage, failureMessage)
        XCTAssertEqual(viewModel.currentTranscription?.id, meeting.id)
    }

    func testSwitchingMeetingsPreservesUnrelatedDiagnosticAfterNotesFailure() async throws {
        let previous = Transcription(fileName: "Previous", sourceType: .meeting)
        let next = Transcription(fileName: "Next", sourceType: .meeting)
        mockRepo.transcriptions = [previous, next]
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = previous
        mockRepo.saveError = NSError(domain: "notes-write", code: 1)
        let saved = await viewModel.updateMeetingNotes(for: previous, to: "Unsaved draft")
        XCTAssertFalse(saved)
        let headline = try XCTUnwrap(viewModel.errorMessage)
        viewModel.setError(message: headline, detail: "Another feature owns this identical headline")

        viewModel.currentTranscription = next

        XCTAssertEqual(viewModel.errorMessage, headline)
        XCTAssertEqual(viewModel.errorDetail, "Another feature owns this identical headline")
        mockRepo.saveError = nil
        let nextSaved = await viewModel.updateMeetingNotes(for: next, to: "Saved next draft")
        XCTAssertTrue(nextSaved)
        XCTAssertEqual(viewModel.errorMessage, headline)
        XCTAssertEqual(viewModel.errorDetail, "Another feature owns this identical headline")
    }

    func testAutosavingAnotherMeetingPreservesVisibleMeetingNotesError() async throws {
        let visible = Transcription(fileName: "Visible", sourceType: .meeting)
        let background = Transcription(fileName: "Background", sourceType: .meeting)
        mockRepo.transcriptions = [visible, background]
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = visible
        mockRepo.saveError = NSError(domain: "write", code: 1)
        let failed = await viewModel.updateMeetingNotes(for: visible, to: "Failed draft")
        XCTAssertFalse(failed)
        let failureMessage = try XCTUnwrap(viewModel.errorMessage)
        mockRepo.saveError = nil
        let saved = await viewModel.updateMeetingNotes(for: background, to: "Background draft")
        XCTAssertTrue(saved)
        XCTAssertEqual(viewModel.errorMessage, failureMessage)
    }

    func testUpdateCurrentMeetingNotesReportsArtifactFailureWithoutRollingBackDatabase() async throws {
        let artifactStore = RecordingMeetingArtifactStore(shouldFail: true)
        viewModel = TranscriptionViewModel(meetingArtifactStore: artifactStore)
        let meeting = Transcription(
            fileName: "Design Review",
            status: .completed,
            sourceType: .meeting
        )
        mockRepo.transcriptions = [meeting]
        viewModel.configure(
            transcriptionService: mockService,
            transcriptionRepo: mockRepo,
            promptResultRepo: mockPromptResultRepo
        )
        viewModel.currentTranscription = meeting

        let saved = await viewModel.updateCurrentMeetingNotes(to: "Saved despite artifact failure")
        XCTAssertTrue(saved)

        try await waitUntil { self.viewModel.meetingNotesArtifactWarning != nil }
        viewModel.loadPersistedContent()
        XCTAssertNotNil(viewModel.meetingNotesArtifactWarning)
        let otherMeeting = Transcription(
            fileName: "Other Meeting",
            status: .completed,
            sourceType: .meeting
        )
        viewModel.currentTranscription = otherMeeting
        XCTAssertNil(viewModel.meetingNotesArtifactWarning)
        viewModel.currentTranscription = try XCTUnwrap(mockRepo.fetch(id: meeting.id))
        XCTAssertNotNil(viewModel.meetingNotesArtifactWarning)
        XCTAssertEqual(
            try XCTUnwrap(mockRepo.fetch(id: meeting.id)).userNotes,
            "Saved despite artifact failure"
        )
        XCTAssertEqual(viewModel.currentTranscription?.userNotes, "Saved despite artifact failure")
    }

    func testOverlappingMeetingNoteSavesMaterializeLatestValueLast() async throws {
        let artifactStore = RecordingMeetingArtifactStore(materializeDelay: .milliseconds(150))
        viewModel = TranscriptionViewModel(meetingArtifactStore: artifactStore)
        let meeting = Transcription(
            fileName: "Design Review",
            status: .completed,
            sourceType: .meeting
        )
        mockRepo.transcriptions = [meeting]
        viewModel.configure(
            transcriptionService: mockService,
            transcriptionRepo: mockRepo,
            promptResultRepo: mockPromptResultRepo
        )
        viewModel.currentTranscription = meeting

        let firstSave = Task { await viewModel.updateCurrentMeetingNotes(to: "First draft") }
        try await waitUntilAsync { await artifactStore.startedMaterializeCount == 1 }
        let secondSave = Task { await viewModel.updateCurrentMeetingNotes(to: "Final notes") }

        let firstSaved = await firstSave.value
        let secondSaved = await secondSave.value
        XCTAssertTrue(firstSaved)
        XCTAssertTrue(secondSaved)
        let calls = await artifactStore.materializeCalls
        XCTAssertEqual(calls.map(\.transcription.userNotes), ["First draft", "Final notes"])
        XCTAssertEqual(viewModel.currentTranscription?.userNotes, "Final notes")
        XCTAssertEqual(try XCTUnwrap(mockRepo.fetch(id: meeting.id)).userNotes, "Final notes")
    }

    func testNotesArtifactRefreshWaitsForTitleRename() async throws {
        try await assertNotesArtifactRefreshWaitsForRename(speakerRename: false)
    }

    func testNotesArtifactRefreshWaitsForSpeakerRename() async throws {
        try await assertNotesArtifactRefreshWaitsForRename(speakerRename: true)
    }

    private func assertNotesArtifactRefreshWaitsForRename(speakerRename: Bool) async throws {
        let firstStarted = expectation(description: "Rename artifact write started")
        let overlappingWrite = expectation(description: "Notes cannot write artifacts while rename is suspended")
        overlappingWrite.isInverted = true
        let (releaseFirst, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        var releasedFirst = false
        let store = RecordingMeetingArtifactStore(beforeMaterialize: { call in
            if call == 1 {
                firstStarted.fulfill()
                for await _ in releaseFirst { break }
            } else {
                await MainActor.run {
                    if !releasedFirst { overlappingWrite.fulfill() }
                }
            }
        })
        viewModel = TranscriptionViewModel(meetingArtifactStore: store)
        let fixture = try makeMeetingArtifactFixture(namePrefix: "notes-rename-serialized")
        defer { try? FileManager.default.removeItem(at: fixture.folderURL) }
        let meeting = fixture.meeting
        mockRepo.transcriptions = [meeting]
        viewModel.configure(
            transcriptionService: mockService, transcriptionRepo: mockRepo,
            promptResultRepo: mockPromptResultRepo
        )
        viewModel.currentTranscription = meeting
        if speakerRename {
            viewModel.renameSpeaker(id: "S1", to: "Alice")
        } else {
            viewModel.renameCurrentTranscription(to: "Renamed meeting")
        }
        await fulfillment(of: [firstStarted], timeout: 2)
        let subject = try XCTUnwrap(viewModel)
        let notesSave = Task { await subject.updateMeetingNotes(for: meeting, to: "Final notes") }
        // The database write must proceed even while derived files are blocked.
        try await waitUntil { self.viewModel.currentTranscription?.userNotes == "Final notes" }
        await fulfillment(of: [overlappingWrite], timeout: 0.2)
        releasedFirst = true
        continuation.yield(())
        let saved = await notesSave.value
        XCTAssertTrue(saved)
        let wroteBoth = await store.waitForMaterializeCallCount(2)
        XCTAssertTrue(wroteBoth)
        let calls = await store.materializeCalls
        let concurrency = await store.maxConcurrentMaterializeCount
        XCTAssertEqual(concurrency, 1)
        XCTAssertEqual(calls.last?.transcription.userNotes, "Final notes")
        if speakerRename {
            XCTAssertEqual(calls.last?.transcription.speakers?.first?.label, "Alice")
        } else {
            XCTAssertEqual(calls.last?.transcription.fileName, "Renamed meeting")
        }
    }

    func testCapturedMeetingNotesSaveDoesNotOverwriteNewSelection() async throws {
        let firstMeeting = Transcription(
            fileName: "First Meeting",
            status: .completed,
            sourceType: .meeting
        )
        let secondMeeting = Transcription(
            fileName: "Second Meeting",
            status: .completed,
            sourceType: .meeting
        )
        mockRepo.transcriptions = [firstMeeting, secondMeeting]
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = secondMeeting

        let saved = await viewModel.updateMeetingNotes(
            for: firstMeeting,
            to: "Belongs to the first meeting"
        )

        XCTAssertTrue(saved)
        XCTAssertEqual(
            try XCTUnwrap(mockRepo.fetch(id: firstMeeting.id)).userNotes,
            "Belongs to the first meeting"
        )
        XCTAssertNil(viewModel.currentTranscription?.userNotes)
        XCTAssertEqual(viewModel.currentTranscription?.id, secondMeeting.id)
    }

    // MARK: - Speaker Rename

    func testRenameSpeakerUpdatesInMemoryState() {
        let speakers = [
            SpeakerInfo(id: "S1", label: "Speaker 1"),
            SpeakerInfo(id: "S2", label: "Speaker 2"),
        ]
        let t = Transcription(fileName: "test.mp3", speakers: speakers, status: .completed)
        mockRepo.transcriptions = [t]

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = t

        viewModel.renameSpeaker(id: "S1", to: "Sarah")

        XCTAssertEqual(viewModel.currentTranscription?.speakers?[0].label, "Sarah")
        XCTAssertEqual(viewModel.currentTranscription?.speakers?[1].label, "Speaker 2")
    }

    func testRenameSpeakerUpdatesTranscriptSegmentLabels() {
        let speakers = [
            SpeakerInfo(id: "S1", label: "Speaker 1"),
            SpeakerInfo(id: "S2", label: "Speaker 2"),
        ]
        let t = Transcription(
            fileName: "meeting.wav",
            speakers: speakers,
            transcriptSegments: [
                TranscriptSegmentRecord(
                    startMs: 0,
                    endMs: 500,
                    speakerId: "S1",
                    speakerLabel: "Speaker 1",
                    text: "Hello",
                    wordRange: TranscriptSegmentWordRange(startIndex: 0, endIndexExclusive: 1)
                ),
                TranscriptSegmentRecord(
                    startMs: 500,
                    endMs: 900,
                    speakerId: "S2",
                    speakerLabel: "Speaker 2",
                    text: "there",
                    wordRange: TranscriptSegmentWordRange(startIndex: 1, endIndexExclusive: 2)
                ),
                TranscriptSegmentRecord(
                    startMs: 900,
                    endMs: 1100,
                    speakerId: nil,
                    speakerLabel: "Narrator",
                    text: "aside",
                    wordRange: TranscriptSegmentWordRange(startIndex: 2, endIndexExclusive: 3)
                ),
            ],
            status: .completed
        )
        mockRepo.transcriptions = [t]

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = t

        viewModel.renameSpeaker(id: "S1", to: "Sarah")

        XCTAssertEqual(viewModel.currentTranscription?.transcriptSegments?[0].speakerLabel, "Sarah")
        XCTAssertEqual(viewModel.currentTranscription?.transcriptSegments?[1].speakerLabel, "Speaker 2")
        XCTAssertEqual(viewModel.currentTranscription?.transcriptSegments?[2].speakerLabel, "Narrator")

        let updated = viewModel.transcriptions.first { $0.id == t.id }
        XCTAssertEqual(updated?.transcriptSegments?[0].speakerLabel, "Sarah")
        XCTAssertEqual(updated?.transcriptSegments?[1].speakerLabel, "Speaker 2")
        XCTAssertEqual(updated?.transcriptSegments?[2].speakerLabel, "Narrator")
    }

    func testRenameSpeakerUpdatesMatchingTranscriptionsRow() {
        let speakers = [
            SpeakerInfo(id: "S1", label: "Speaker 1"),
            SpeakerInfo(id: "S2", label: "Speaker 2"),
        ]
        let t = Transcription(fileName: "meeting.wav", speakers: speakers, status: .completed)
        var listRow = t
        listRow.fileName = "library-row-title.wav"
        let other = Transcription(
            fileName: "other.wav",
            speakers: [SpeakerInfo(id: "S1", label: "Other speaker")],
            status: .completed
        )
        mockRepo.transcriptions = [listRow, other]

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = t

        viewModel.renameSpeaker(id: "S1", to: "Sarah")

        let updated = viewModel.transcriptions.first { $0.id == t.id }
        XCTAssertEqual(updated?.speakers?[0].label, "Sarah")
        XCTAssertEqual(updated?.speakers?[1].label, "Speaker 2")
        XCTAssertEqual(updated?.fileName, "library-row-title.wav")

        let unchanged = viewModel.transcriptions.first { $0.id == other.id }
        XCTAssertEqual(unchanged?.speakers?[0].label, "Other speaker")
    }

    func testRenameSpeakerPersistenceFailureRevertsInMemoryState() async throws {
        let speakers = [
            SpeakerInfo(id: "S1", label: "Speaker 1"),
            SpeakerInfo(id: "S2", label: "Speaker 2"),
        ]
        var t = Transcription(
            fileName: "meeting.wav",
            speakers: speakers,
            transcriptSegments: [
                TranscriptSegmentRecord(
                    startMs: 0,
                    endMs: 500,
                    speakerId: "S1",
                    speakerLabel: "Speaker 1",
                    text: "Hello",
                    wordRange: TranscriptSegmentWordRange(startIndex: 0, endIndexExclusive: 1)
                )
            ],
            status: .completed
        )
        let originalUpdatedAt = Date(timeIntervalSince1970: 1_234)
        t.updatedAt = originalUpdatedAt
        let other = Transcription(
            fileName: "other.wav",
            speakers: [SpeakerInfo(id: "S1", label: "Other speaker")],
            status: .completed
        )
        mockRepo.transcriptions = [t, other]
        mockRepo.updateSpeakersError = NSError(domain: "test", code: 1)

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = t

        viewModel.renameSpeaker(id: "S1", to: "Sarah")

        try await waitUntil {
            self.viewModel.currentTranscription?.speakers?[0].label == "Speaker 1"
        }
        XCTAssertEqual(viewModel.currentTranscription?.speakers?[1].label, "Speaker 2")
        XCTAssertEqual(viewModel.currentTranscription?.transcriptSegments?[0].speakerLabel, "Speaker 1")
        XCTAssertEqual(viewModel.currentTranscription?.updatedAt, originalUpdatedAt)

        let reverted = viewModel.transcriptions.first { $0.id == t.id }
        XCTAssertEqual(reverted?.speakers?[0].label, "Speaker 1")
        XCTAssertEqual(reverted?.speakers?[1].label, "Speaker 2")
        XCTAssertEqual(reverted?.transcriptSegments?[0].speakerLabel, "Speaker 1")
        XCTAssertEqual(reverted?.updatedAt, originalUpdatedAt)

        let unchanged = viewModel.transcriptions.first { $0.id == other.id }
        XCTAssertEqual(unchanged?.speakers?[0].label, "Other speaker")
        XCTAssertEqual(mockRepo.updateSpeakersCalls.count, 1)
        XCTAssertEqual(viewModel.errorMessage, "Failed to save speaker rename. The previous label was restored.")
    }

    func testRenameSpeakerStaleFailureDoesNotClobberLaterSuccessfulRename() async throws {
        let speakers = [
            SpeakerInfo(id: "S1", label: "Speaker 1"),
            SpeakerInfo(id: "S2", label: "Speaker 2"),
        ]
        let t = Transcription(fileName: "meeting.wav", speakers: speakers, status: .completed)
        let probe = SlowFirstSpeakerUpdateFailure()
        mockRepo.transcriptions = [t]
        mockRepo.updateSpeakersHandler = { id, speakers in
            try probe.handleUpdate(id: id, speakers: speakers)
        }

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = t

        viewModel.renameSpeaker(id: "S1", to: "Alice")
        try await waitUntil {
            probe.firstUpdateStarted
        }

        viewModel.renameSpeaker(id: "S1", to: "Bob")
        XCTAssertEqual(viewModel.currentTranscription?.speakers?[0].label, "Bob")

        try await waitUntil {
            probe.count == 2
        }
        try await Task.sleep(for: .milliseconds(300))

        XCTAssertEqual(viewModel.currentTranscription?.speakers?[0].label, "Bob")
        XCTAssertEqual(viewModel.currentTranscription?.speakers?[1].label, "Speaker 2")

        let updated = viewModel.transcriptions.first { $0.id == t.id }
        XCTAssertEqual(updated?.speakers?[0].label, "Bob")
        XCTAssertEqual(updated?.speakers?[1].label, "Speaker 2")
        XCTAssertNil(viewModel.errorMessage)
    }

    func testRenameSpeakerPersistsToRepo() async throws {
        let speakers = [SpeakerInfo(id: "S1", label: "Speaker 1")]
        let t = Transcription(fileName: "test.mp3", speakers: speakers, status: .completed)
        mockRepo.transcriptions = [t]

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = t

        viewModel.renameSpeaker(id: "S1", to: "Alice")

        try await waitUntil {
            self.mockRepo.updateSpeakersCalls.count == 1
        }
        XCTAssertEqual(mockRepo.updateSpeakersCalls.count, 1)
        XCTAssertEqual(mockRepo.updateSpeakersCalls[0].speakers?[0].label, "Alice")
    }

    func testRenameSpeakerIgnoresEmptyLabel() {
        let speakers = [SpeakerInfo(id: "S1", label: "Speaker 1")]
        let t = Transcription(fileName: "test.mp3", speakers: speakers, status: .completed)
        mockRepo.transcriptions = [t]

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = t

        viewModel.renameSpeaker(id: "S1", to: "   ")

        XCTAssertEqual(viewModel.currentTranscription?.speakers?[0].label, "Speaker 1")
        XCTAssertTrue(mockRepo.updateSpeakersCalls.isEmpty)
    }

    func testRenameSpeakerIgnoresUnknownId() {
        let speakers = [SpeakerInfo(id: "S1", label: "Speaker 1")]
        let t = Transcription(fileName: "test.mp3", speakers: speakers, status: .completed)
        mockRepo.transcriptions = [t]

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = t

        viewModel.renameSpeaker(id: "S999", to: "Nobody")

        XCTAssertEqual(viewModel.currentTranscription?.speakers?[0].label, "Speaker 1")
        XCTAssertTrue(mockRepo.updateSpeakersCalls.isEmpty)
    }

    func testRenameSpeakerNoOpWithoutCurrentTranscription() {
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)

        viewModel.renameSpeaker(id: "S1", to: "Alice")

        XCTAssertTrue(mockRepo.updateSpeakersCalls.isEmpty)
    }

    func testRenameSpeakerEmptySpeakersArrayIsNoOp() {
        let t = Transcription(fileName: "test.mp3", speakers: [], status: .completed)
        mockRepo.transcriptions = [t]

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = t

        viewModel.renameSpeaker(id: "S1", to: "Alice")

        XCTAssertTrue(mockRepo.updateSpeakersCalls.isEmpty)
        XCTAssertEqual(viewModel.currentTranscription?.speakers?.count, 0)
    }

    func testRenameSpeakerSameLabelIsNoOp() {
        let speakers = [SpeakerInfo(id: "S1", label: "Alice")]
        let t = Transcription(fileName: "test.mp3", speakers: speakers, status: .completed)
        mockRepo.transcriptions = [t]

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = t

        viewModel.renameSpeaker(id: "S1", to: "Alice")

        XCTAssertTrue(mockRepo.updateSpeakersCalls.isEmpty, "Same label should not trigger DB write")
    }

    func testRenameSpeakerTrimsWhitespace() {
        let speakers = [SpeakerInfo(id: "S1", label: "Speaker 1")]
        let t = Transcription(fileName: "test.mp3", speakers: speakers, status: .completed)
        mockRepo.transcriptions = [t]

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = t

        viewModel.renameSpeaker(id: "S1", to: "  Alice  ")

        XCTAssertEqual(viewModel.currentTranscription?.speakers?[0].label, "Alice")
    }

    func testRenameSpeakerRefreshesMeetingArtifactWithUpdatedLabels() async throws {
        let artifactStore = RecordingMeetingArtifactStore()
        viewModel = TranscriptionViewModel(meetingArtifactStore: artifactStore)
        let oldUpdatedAt = Date(timeIntervalSince1970: 1_000)

        let folderURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("speaker-rename-artifact-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folderURL) }
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        let audioURL = folderURL.appendingPathComponent("meeting-playback.m4a")
        FileManager.default.createFile(atPath: audioURL.path, contents: Data([0]))

        let speakers = [SpeakerInfo(id: "S1", label: "Speaker 1")]
        let meeting = Transcription(
            fileName: "Design Review",
            filePath: audioURL.path,
            rawTranscript: "Hello there.",
            wordTimestamps: [
                WordTimestamp(
                    word: "Hello",
                    startMs: 0,
                    endMs: 300,
                    confidence: 0.99,
                    speakerId: "S1"
                ),
                WordTimestamp(
                    word: "there.",
                    startMs: 320,
                    endMs: 600,
                    confidence: 0.98,
                    speakerId: "S1"
                ),
            ],
            speakers: speakers,
            status: .completed,
            sourceType: .meeting,
            updatedAt: oldUpdatedAt
        )
        mockRepo.transcriptions = [meeting]
        mockPromptResultRepo.promptResults = [
            PromptResult(
                transcriptionId: meeting.id,
                promptName: "Summary",
                promptContent: "Summarize.",
                content: "Ship it."
            )
        ]

        viewModel.configure(
            transcriptionService: mockService,
            transcriptionRepo: mockRepo,
            promptResultRepo: mockPromptResultRepo
        )
        viewModel.currentTranscription = meeting

        viewModel.renameSpeaker(id: "S1", to: "Alice")

        try await waitUntilAsync { await artifactStore.materializeCallCount == 1 }
        let calls = await artifactStore.materializeCalls
        let call = try XCTUnwrap(calls.first)
        XCTAssertEqual(call.transcription.speakers?.first?.label, "Alice")
        XCTAssertGreaterThan(call.transcription.updatedAt, oldUpdatedAt)
        XCTAssertEqual(call.promptResults.count, 1)
        XCTAssertEqual(viewModel.transcriptions.first?.speakers?.first?.label, "Alice")
    }

    func testRenameSpeakerSkipsStaleArtifactRefreshAfterNewerRename() async throws {
        let artifactStore = RecordingMeetingArtifactStore()
        viewModel = TranscriptionViewModel(meetingArtifactStore: artifactStore)

        let folderURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("speaker-rename-artifact-stale-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folderURL) }
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        let audioURL = folderURL.appendingPathComponent("meeting-playback.m4a")
        FileManager.default.createFile(atPath: audioURL.path, contents: Data([0]))

        let speakers = [SpeakerInfo(id: "S1", label: "Speaker 1")]
        let meeting = Transcription(
            fileName: "Design Review",
            filePath: audioURL.path,
            rawTranscript: "Hello there.",
            wordTimestamps: [
                WordTimestamp(
                    word: "Hello",
                    startMs: 0,
                    endMs: 300,
                    confidence: 0.99,
                    speakerId: "S1"
                )
            ],
            speakers: speakers,
            status: .completed,
            sourceType: .meeting
        )
        let probe = SlowFirstSpeakerUpdateSuccess()
        mockRepo.transcriptions = [meeting]
        mockRepo.updateSpeakersHandler = { id, speakers in
            probe.handleUpdate(id: id, speakers: speakers)
        }

        viewModel.configure(
            transcriptionService: mockService,
            transcriptionRepo: mockRepo,
            promptResultRepo: mockPromptResultRepo
        )
        viewModel.currentTranscription = meeting

        viewModel.renameSpeaker(id: "S1", to: "Alice")
        try await waitUntil {
            probe.firstUpdateStarted
        }

        viewModel.renameSpeaker(id: "S1", to: "Bob")

        try await waitUntilAsync { await artifactStore.materializeCallCount == 1 }
        try await Task.sleep(for: .milliseconds(300))

        let calls = await artifactStore.materializeCalls
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.transcription.speakers?.first?.label, "Bob")
        XCTAssertEqual(viewModel.currentTranscription?.speakers?.first?.label, "Bob")
    }

    func testRenameSpeakerRefreshesMeetingArtifactAfterNavigatingAway() async throws {
        let artifactStore = RecordingMeetingArtifactStore()
        viewModel = TranscriptionViewModel(meetingArtifactStore: artifactStore)

        let fixture = try makeMeetingArtifactFixture(namePrefix: "speaker-rename-artifact-navigation")
        defer { try? FileManager.default.removeItem(at: fixture.folderURL) }
        let meeting = fixture.meeting
        let other = Transcription(
            fileName: "other.wav",
            speakers: [SpeakerInfo(id: "S1", label: "Other speaker")],
            status: .completed
        )
        mockRepo.transcriptions = [meeting, other]

        viewModel.configure(
            transcriptionService: mockService,
            transcriptionRepo: mockRepo,
            promptResultRepo: mockPromptResultRepo
        )
        viewModel.currentTranscription = meeting

        viewModel.renameSpeaker(id: "S1", to: "Alice")
        viewModel.currentTranscription = other

        try await waitUntilAsync { await artifactStore.materializeCallCount == 1 }
        let calls = await artifactStore.materializeCalls
        XCTAssertEqual(calls.first?.transcription.id, meeting.id)
        XCTAssertEqual(calls.first?.transcription.speakers?.first?.label, "Alice")
        XCTAssertEqual(viewModel.currentTranscription?.id, other.id)
    }

    func testRenameSpeakerSerializesOverlappingArtifactRefreshes() async throws {
        let artifactStore = RecordingMeetingArtifactStore(materializeDelay: .milliseconds(200))
        viewModel = TranscriptionViewModel(meetingArtifactStore: artifactStore)

        let fixture = try makeMeetingArtifactFixture(namePrefix: "speaker-rename-artifact-serialized")
        defer { try? FileManager.default.removeItem(at: fixture.folderURL) }
        let meeting = fixture.meeting
        mockRepo.transcriptions = [meeting]

        viewModel.configure(
            transcriptionService: mockService,
            transcriptionRepo: mockRepo,
            promptResultRepo: mockPromptResultRepo
        )
        viewModel.currentTranscription = meeting

        viewModel.renameSpeaker(id: "S1", to: "Alice")
        try await waitUntilAsync { await artifactStore.startedMaterializeCount == 1 }

        viewModel.renameSpeaker(id: "S1", to: "Bob")

        try await waitUntilAsync(timeout: .seconds(2)) { await artifactStore.materializeCallCount == 2 }
        let calls = await artifactStore.materializeCalls
        let maxConcurrentMaterializeCount = await artifactStore.maxConcurrentMaterializeCount
        XCTAssertEqual(maxConcurrentMaterializeCount, 1)
        XCTAssertEqual(calls.last?.transcription.speakers?.first?.label, "Bob")
    }

    func testRenameSpeakerRefreshesArtifactFromPersistedStateWhenNewerRenameFails() async throws {
        let artifactStore = RecordingMeetingArtifactStore()
        viewModel = TranscriptionViewModel(meetingArtifactStore: artifactStore)

        let fixture = try makeMeetingArtifactFixture(namePrefix: "speaker-rename-artifact-failed-rename")
        defer { try? FileManager.default.removeItem(at: fixture.folderURL) }
        let meeting = fixture.meeting
        let probe = FailSecondSpeakerUpdate()
        mockRepo.transcriptions = [meeting]
        mockRepo.updateSpeakersHandler = { _, _ in
            try probe.handleUpdate()
        }

        viewModel.configure(
            transcriptionService: mockService,
            transcriptionRepo: mockRepo,
            promptResultRepo: mockPromptResultRepo
        )
        viewModel.currentTranscription = meeting

        viewModel.renameSpeaker(id: "S1", to: "Alice")
        let firstRefreshCompleted = await artifactStore.waitForMaterializeCallCount(1)
        XCTAssertTrue(firstRefreshCompleted)

        viewModel.renameSpeaker(id: "S1", to: "Bob")

        let failedRenameRefreshCompleted = await artifactStore.waitForMaterializeCallCount(2)
        XCTAssertTrue(failedRenameRefreshCompleted)
        let calls = await artifactStore.materializeCalls
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(calls.last?.transcription.speakers?.first?.label, "Alice")
        XCTAssertEqual(viewModel.currentTranscription?.speakers?.first?.label, "Alice")
        XCTAssertNotNil(viewModel.errorMessage)
    }

    private func makeMeetingArtifactFixture(namePrefix: String) throws -> (meeting: Transcription, folderURL: URL) {
        let folderURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(namePrefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        let audioURL = folderURL.appendingPathComponent("meeting-playback.m4a")
        FileManager.default.createFile(atPath: audioURL.path, contents: Data([0]))
        let meeting = Transcription(
            fileName: "Design Review",
            filePath: audioURL.path,
            rawTranscript: "Hello there.",
            wordTimestamps: [
                WordTimestamp(
                    word: "Hello",
                    startMs: 0,
                    endMs: 300,
                    confidence: 0.99,
                    speakerId: "S1"
                )
            ],
            speakers: [SpeakerInfo(id: "S1", label: "Speaker 1")],
            status: .completed,
            sourceType: .meeting
        )
        return (meeting: meeting, folderURL: folderURL)
    }

    func testRenameCurrentTranscriptionUpdatesStateAndRepo() {
        let t = Transcription(
            fileName: "Meeting Apr 5",
            status: .completed,
            sourceType: .meeting,
            derivedTitle: "Auto Derived Title"
        )
        mockRepo.transcriptions = [t]

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = t

        viewModel.renameCurrentTranscription(to: "Design Review")

        XCTAssertEqual(viewModel.currentTranscription?.fileName, "Design Review")
        XCTAssertEqual(viewModel.currentTranscription?.derivedTitle, "Design Review")
        XCTAssertEqual(viewModel.transcriptions.first?.fileName, "Design Review")
        XCTAssertEqual(viewModel.transcriptions.first?.derivedTitle, "Design Review")
        XCTAssertEqual(mockRepo.updateFileNameCalls.count, 1)
        XCTAssertEqual(mockRepo.updateFileNameCalls[0].fileName, "Design Review")
    }

    func testRenameCurrentTranscriptionPublishesCommittedRowAndRefreshesCanonicalArtifacts() async throws {
        let artifactStore = RecordingMeetingArtifactStore()
        viewModel = TranscriptionViewModel(meetingArtifactStore: artifactStore)
        let oldUpdatedAt = Date(timeIntervalSince1970: 1_000)
        let t = Transcription(
            fileName: "Meeting Apr 5",
            status: .completed,
            sourceType: .meeting,
            derivedTitle: "Auto Derived Title",
            updatedAt: oldUpdatedAt
        )
        let promptResult = PromptResult(
            transcriptionId: t.id,
            promptName: "Summary",
            promptContent: "Summarize",
            content: "Ship it."
        )
        mockRepo.transcriptions = [t]
        mockPromptResultRepo.promptResults = [promptResult]

        viewModel.configure(
            transcriptionService: mockService,
            transcriptionRepo: mockRepo,
            promptResultRepo: mockPromptResultRepo
        )
        viewModel.currentTranscription = t
        var persisted = t
        persisted.rawTranscript = "A newer persisted transcript."
        mockRepo.transcriptions = [persisted]
        var renamedCallbacks: [MeetingRename] = []
        viewModel.onMeetingRenamed = { renamedCallbacks.append($0) }

        viewModel.renameCurrentTranscription(to: "Design Review")
        XCTAssertNil(viewModel.errorMessage)
        XCTAssertEqual(viewModel.currentTranscription?.fileName, "Design Review")
        XCTAssertEqual(viewModel.currentTranscription?.rawTranscript, persisted.rawTranscript)
        XCTAssertEqual(viewModel.transcriptions.first?.rawTranscript, persisted.rawTranscript)
        XCTAssertEqual(renamedCallbacks.map(\.id), [t.id])
        XCTAssertEqual(renamedCallbacks.map(\.title), ["Design Review"])

        try await waitUntilAsync { await artifactStore.materializeCallCount == 1 }
        let calls = await artifactStore.materializeCalls
        let call = try XCTUnwrap(calls.first)
        XCTAssertEqual(call.transcription.fileName, "Design Review")
        XCTAssertEqual(call.transcription.derivedTitle, "Design Review")
        XCTAssertEqual(call.transcription.rawTranscript, persisted.rawTranscript)
        XCTAssertGreaterThan(call.transcription.updatedAt, oldUpdatedAt)
        XCTAssertEqual(call.promptResults.map(\.id), [promptResult.id])
    }

    func testRenameCurrentTranscriptionPublishesCommittedRowWhenArtifactReadFails() {
        let meeting = Transcription(fileName: "Old", status: .completed, sourceType: .meeting)
        mockRepo.transcriptions = [meeting]
        mockRepo.fetchError = LocalTitleRenameTestError.persistenceFailed
        viewModel.configure(
            transcriptionService: mockService, transcriptionRepo: mockRepo,
            promptResultRepo: mockPromptResultRepo
        )
        viewModel.currentTranscription = meeting
        var renamedTitles: [String] = []
        viewModel.onMeetingRenamed = { renamedTitles.append($0.title) }

        viewModel.renameCurrentTranscription(to: "New")

        XCTAssertNil(viewModel.errorMessage)
        XCTAssertEqual(viewModel.currentTranscription?.fileName, "New")
        XCTAssertEqual(mockRepo.transcriptions.first?.fileName, "New")
        XCTAssertEqual(renamedTitles, ["New"])
    }

    func testDebouncedNotesWritesDeferArtifactsUntilExplicitRefresh() async {
        let store = RecordingMeetingArtifactStore()
        viewModel = TranscriptionViewModel(meetingArtifactStore: store)
        let meeting = Transcription(fileName: "Meeting", status: .completed, sourceType: .meeting)
        mockRepo.transcriptions = [meeting]
        viewModel.configure(
            transcriptionService: mockService, transcriptionRepo: mockRepo,
            promptResultRepo: mockPromptResultRepo
        )
        viewModel.currentTranscription = meeting

        for text in ["First", "Latest"] {
            let saved = await viewModel.updateMeetingNotes(for: meeting, to: text, refreshArtifacts: false)
            XCTAssertTrue(saved)
        }
        XCTAssertEqual(mockRepo.transcriptions.first?.userNotes, "Latest")
        let beforeFlush = await store.materializeCallCount
        XCTAssertEqual(beforeFlush, 0)

        await viewModel.refreshMeetingNotesArtifacts(for: meeting.id)
        let calls = await store.materializeCalls
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.transcription.userNotes, "Latest")
    }

    func testRenameCurrentTranscriptionSkipsArtifactRefreshWithoutPromptResultRepo() async throws {
        viewModel = TranscriptionViewModel(meetingArtifactStore: MeetingArtifactStore())
        let folderURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("TranscriptionViewModelTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folderURL) }
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        let audioURL = folderURL.appendingPathComponent("meeting-playback.m4a")
        try Data("audio".utf8).write(to: audioURL)

        let t = Transcription(
            fileName: "Meeting Apr 5",
            filePath: audioURL.path,
            rawTranscript: "Keep the prompt results.",
            status: .completed,
            sourceType: .meeting
        )
        let promptResult = PromptResult(
            transcriptionId: t.id,
            promptName: "Summary",
            promptContent: "Summarize",
            content: "This result must stay materialized."
        )
        _ = try await MeetingArtifactStore().materialize(
            transcription: t,
            promptResults: [promptResult]
        )

        let markdownURL = folderURL.appendingPathComponent(MeetingArtifactStore.markdownFileName)
        let resultMarkdownURL =
            folderURL
            .appendingPathComponent(MeetingArtifactStore.promptResultsDirectoryName)
            .appendingPathComponent("01-Summary.md")
        let beforeMarkdown = try String(contentsOf: markdownURL, encoding: .utf8)
        let beforeResultMarkdown = try String(contentsOf: resultMarkdownURL, encoding: .utf8)
        XCTAssertTrue(beforeMarkdown.contains("promptResultCount: 1"))
        XCTAssertTrue(beforeMarkdown.contains("## Prompt Results"))
        XCTAssertTrue(beforeResultMarkdown.contains("This result must stay materialized."))

        mockRepo.transcriptions = [t]
        viewModel.configure(
            transcriptionService: mockService,
            transcriptionRepo: mockRepo
        )
        viewModel.currentTranscription = t

        viewModel.renameCurrentTranscription(to: "Design Review")
        try await Task.sleep(for: .milliseconds(100))

        let afterMarkdown = try String(contentsOf: markdownURL, encoding: .utf8)
        let afterResultMarkdown = try String(contentsOf: resultMarkdownURL, encoding: .utf8)
        XCTAssertEqual(afterMarkdown, beforeMarkdown)
        XCTAssertEqual(afterResultMarkdown, beforeResultMarkdown)
        XCTAssertTrue(afterMarkdown.contains("promptResultCount: 1"))
        XCTAssertTrue(afterMarkdown.contains("## Prompt Results"))
    }

    func testRenameCurrentTranscriptionTrimsWhitespace() {
        let t = Transcription(fileName: "Meeting Apr 5", status: .completed, sourceType: .meeting)
        mockRepo.transcriptions = [t]

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = t

        viewModel.renameCurrentTranscription(to: "  Design Review  ")

        XCTAssertEqual(viewModel.currentTranscription?.fileName, "Design Review")
    }

    func testRenameCurrentTranscriptionSurfacesPersistenceFailure() {
        let t = Transcription(
            fileName: "Meeting Apr 5",
            status: .completed,
            sourceType: .meeting,
            derivedTitle: "Auto Derived Title"
        )
        mockRepo.transcriptions = [t]
        mockRepo.updateFileNameError = LocalTitleRenameTestError.persistenceFailed
        var renamedCallbacks: [MeetingRename] = []
        viewModel.onMeetingRenamed = { renamedCallbacks.append($0) }

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = t

        viewModel.renameCurrentTranscription(to: "Design Review")

        XCTAssertEqual(mockRepo.updateFileNameCalls.count, 1)
        XCTAssertEqual(viewModel.currentTranscription?.fileName, "Meeting Apr 5")
        XCTAssertEqual(viewModel.transcriptions.first?.fileName, "Meeting Apr 5")
        XCTAssertTrue(viewModel.errorMessage?.contains("Failed to rename transcription") ?? false)
        XCTAssertTrue(renamedCallbacks.isEmpty)
    }

    func testRenameCurrentTranscriptionRejectsMissingRowWithoutSuccessSideEffects() async {
        let artifactStore = RecordingMeetingArtifactStore()
        viewModel = TranscriptionViewModel(meetingArtifactStore: artifactStore)
        let meeting = Transcription(fileName: "Meeting Apr 5", status: .completed, sourceType: .meeting)
        mockRepo.transcriptions = [meeting]
        viewModel.configure(
            transcriptionService: mockService,
            transcriptionRepo: mockRepo,
            promptResultRepo: mockPromptResultRepo
        )
        viewModel.currentTranscription = meeting
        mockRepo.transcriptions = []
        var renamedCallbacks: [MeetingRename] = []
        viewModel.onMeetingRenamed = { renamedCallbacks.append($0) }

        viewModel.renameCurrentTranscription(to: "Design Review")

        XCTAssertNotNil(viewModel.errorMessage)
        XCTAssertEqual(viewModel.currentTranscription?.fileName, meeting.fileName)
        XCTAssertEqual(viewModel.transcriptions.first?.fileName, meeting.fileName)
        XCTAssertTrue(renamedCallbacks.isEmpty)
        let materialized = await artifactStore.waitForMaterializeCallCount(1, timeout: .milliseconds(100))
        XCTAssertFalse(materialized)
    }

    func testRenameCurrentTranscriptionIgnoresEmptyName() {
        let t = Transcription(fileName: "Meeting Apr 5", status: .completed, sourceType: .meeting)
        mockRepo.transcriptions = [t]

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = t

        viewModel.renameCurrentTranscription(to: "   ")

        XCTAssertEqual(viewModel.currentTranscription?.fileName, "Meeting Apr 5")
        XCTAssertTrue(mockRepo.updateFileNameCalls.isEmpty)
    }

    func testRenameCurrentLocalTranscriptionTitleUpdatesOverrideOnly() {
        let t = Transcription(
            fileName: "IMG_1942.m4a",
            filePath: "/tmp/IMG_1942.m4a",
            status: .completed,
            sourceType: .file,
            derivedTitle: "Auto Derived Title"
        )
        mockRepo.transcriptions = [t]

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = t
        viewModel.transcriptions = [t]

        viewModel.renameCurrentTranscriptionTitle(to: "  Q3 Vendor Notes  ")

        XCTAssertEqual(viewModel.currentTranscription?.titleOverride, "Q3 Vendor Notes")
        XCTAssertEqual(viewModel.currentTranscription?.effectiveDisplayTitle, "Q3 Vendor Notes")
        XCTAssertEqual(viewModel.currentTranscription?.fileName, "IMG_1942.m4a")
        XCTAssertEqual(viewModel.currentTranscription?.filePath, "/tmp/IMG_1942.m4a")
        XCTAssertEqual(viewModel.currentTranscription?.derivedTitle, "Auto Derived Title")
        XCTAssertEqual(viewModel.transcriptions.first?.titleOverride, "Q3 Vendor Notes")
        XCTAssertEqual(mockRepo.updateTitleOverrideCalls.count, 1)
        XCTAssertEqual(mockRepo.updateTitleOverrideCalls[0].titleOverride, "Q3 Vendor Notes")
        XCTAssertTrue(mockRepo.updateFileNameCalls.isEmpty)
    }

    func testRenameCurrentLocalTranscriptionTitleIgnoresBlankAndNoOpTitle() {
        let t = Transcription(
            fileName: "IMG_1942.m4a",
            status: .completed,
            sourceType: .file,
            derivedTitle: "Auto Derived Title"
        )
        mockRepo.transcriptions = [t]

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = t

        viewModel.renameCurrentTranscriptionTitle(to: "   ")
        viewModel.renameCurrentTranscriptionTitle(to: "IMG_1942.m4a")

        XCTAssertNil(viewModel.currentTranscription?.titleOverride)
        XCTAssertEqual(viewModel.currentTranscription?.effectiveDisplayTitle, "IMG_1942.m4a")
        XCTAssertTrue(mockRepo.updateTitleOverrideCalls.isEmpty)
    }

    func testRenameCurrentLocalTranscriptionTitleSurfacesPersistenceFailure() {
        let t = Transcription(
            fileName: "IMG_1942.m4a",
            status: .completed,
            sourceType: .file,
            derivedTitle: "Auto Derived Title"
        )
        mockRepo.transcriptions = [t]
        mockRepo.updateTitleOverrideError = LocalTitleRenameTestError.persistenceFailed

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = t

        viewModel.renameCurrentTranscriptionTitle(to: "Q3 Vendor Notes")

        XCTAssertEqual(mockRepo.updateTitleOverrideCalls.count, 1)
        XCTAssertNil(viewModel.currentTranscription?.titleOverride)
        XCTAssertTrue(viewModel.errorMessage?.contains("Failed to rename transcription") ?? false)
    }

    // MARK: - Tab Visibility

    func testShowTabsTrueWhenLLMAvailable() {
        let llm = MockLLMService()
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo, llmService: llm)
        XCTAssertTrue(viewModel.showTabs)
    }

    func testShowTabsTrueWhenSavedSummaryExists() {
        let transcription = Transcription(fileName: "test.mp3", status: .completed)
        mockPromptResultRepo.promptResults = [
            PromptResult(
                transcriptionId: transcription.id,
                promptName: "Concise Summary",
                promptContent: Prompt.defaultPrompt.content,
                content: "A summary"
            )
        ]
        viewModel.configure(
            transcriptionService: mockService,
            transcriptionRepo: mockRepo,
            promptResultRepo: mockPromptResultRepo
        )
        viewModel.currentTranscription = transcription
        XCTAssertFalse(viewModel.llmAvailable)
        XCTAssertTrue(viewModel.showTabs)
        XCTAssertTrue(viewModel.hasPromptResultTabs)
    }

    func testShowTabsTrueWhenHasConversations() {
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = Transcription(
            fileName: "test.mp3",
            status: .completed
        )
        viewModel.hasConversations = true
        XCTAssertFalse(viewModel.llmAvailable)
        XCTAssertTrue(viewModel.showTabs)
    }

    func testShowTabsFalseWhenNothingAvailable() {
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = Transcription(fileName: "test.mp3", status: .completed)
        XCTAssertFalse(viewModel.showTabs)
    }

    func testShowTabsTrueForSavedMeetingWithoutAIResultsOrChat() {
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.currentTranscription = Transcription(
            fileName: "meeting.m4a",
            status: .completed,
            sourceType: .meeting
        )

        XCTAssertFalse(viewModel.llmAvailable)
        XCTAssertFalse(viewModel.hasPromptResultTabs)
        XCTAssertFalse(viewModel.hasConversations)
        XCTAssertTrue(viewModel.showTabs)
    }

    func testUpdateConversationStatusUpdatesShowTabs() {
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        let transcription = Transcription(
            fileName: "test.mp3",
            status: .completed
        )
        viewModel.currentTranscription = transcription
        viewModel.hasConversations = true

        XCTAssertTrue(viewModel.showTabs)

        viewModel.updateConversationStatus(id: transcription.id, hasConversations: false)

        XCTAssertFalse(viewModel.showTabs)
        XCTAssertFalse(viewModel.hasConversations)
    }

    // MARK: - Persisted Content

    func testLoadPersistedContentRefreshesPromptResultTabsWithoutRefetchingRow() {
        let handed = Transcription(
            fileName: "handed.mp3",
            rawTranscript: "already loaded from Library",
            status: .completed
        )
        var stored = handed
        stored.rawTranscript = "stale or different DB copy"
        stored.fileName = "from-db.mp3"
        mockRepo.transcriptions = [stored]

        viewModel.configure(
            transcriptionService: mockService,
            transcriptionRepo: mockRepo,
            promptResultRepo: mockPromptResultRepo
        )
        viewModel.currentTranscription = handed

        mockPromptResultRepo.promptResults = [
            PromptResult(
                transcriptionId: handed.id,
                promptName: "Concise Summary",
                promptContent: Prompt.defaultPrompt.content,
                content: "Migrated summary"
            )
        ]

        viewModel.loadPersistedContent()

        XCTAssertTrue(viewModel.hasPromptResultTabs)
        XCTAssertEqual(viewModel.currentTranscription?.rawTranscript, "already loaded from Library")
        XCTAssertEqual(viewModel.currentTranscription?.fileName, "handed.mp3")
    }

    func testCurrentTranscriptionRevisionAdvancesForSelectionEditAndRevert() {
        let transcription = Transcription(
            fileName: "editable.mp3",
            rawTranscript: "Original transcript",
            status: .completed
        )
        mockRepo.transcriptions = [transcription]
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)

        let beforeSelection = viewModel.currentTranscriptionRevision
        viewModel.currentTranscription = transcription
        let afterSelection = viewModel.currentTranscriptionRevision

        XCTAssertGreaterThan(afterSelection, beforeSelection)
        XCTAssertTrue(viewModel.updateCurrentTranscriptText(to: "Edited transcript"))
        let afterEdit = viewModel.currentTranscriptionRevision
        XCTAssertGreaterThan(afterEdit, afterSelection)

        XCTAssertTrue(viewModel.revertCurrentTranscriptToOriginal())
        XCTAssertGreaterThan(viewModel.currentTranscriptionRevision, afterEdit)
    }

    // MARK: - Retranscribe

    func testRetranscribeUpdatesOriginalRecordInPlace() async throws {
        let tmpFile = FileManager.default.temporaryDirectory.appendingPathComponent("retranscribe-test.mp3")
        FileManager.default.createFile(atPath: tmpFile.path, contents: Data([0]))
        defer { try? FileManager.default.removeItem(at: tmpFile) }

        let createdAt = Date(timeIntervalSince1970: 1234)
        let original = Transcription(
            id: UUID(),
            createdAt: createdAt,
            fileName: "lecture.mp3",
            filePath: tmpFile.path,
            rawTranscript: "Old transcript",
            status: .completed,
            sourceURL: "https://youtube.com/watch?v=abc123",
            thumbnailURL: "https://img.youtube.com/vi/abc123/default.jpg",
            channelName: "Channel",
            videoDescription: "Description",
            isFavorite: true,
            sourceType: .youtube
        )
        mockRepo.transcriptions = [original]

        let newResult = Transcription(
            fileName: tmpFile.lastPathComponent,
            rawTranscript: "New transcript",
            status: .completed
        )
        await mockService.configure(result: newResult)

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)

        viewModel.retranscribe(original)

        try await Task.sleep(for: .milliseconds(300))

        XCTAssertTrue(
            mockRepo.deleteCalledWith.isEmpty,
            "Retranscribe should update the existing transcription instead of deleting it")

        // Existing record should be updated in place with the new transcript payload.
        let saved = mockRepo.transcriptions
        XCTAssertEqual(saved.count, 1, "Should still have exactly one record after retranscribe")
        XCTAssertEqual(saved.first?.id, original.id, "Retranscribe should preserve transcription identity")
        XCTAssertEqual(saved.first?.createdAt, createdAt, "Should preserve original creation date")
        XCTAssertEqual(saved.first?.isFavorite, true, "Should preserve favorite state")
        XCTAssertEqual(saved.first?.rawTranscript, "New transcript", "Should replace transcript content")
        XCTAssertEqual(saved.first?.fileName, "lecture.mp3", "Should preserve original fileName")
        XCTAssertEqual(
            saved.first?.sourceURL, "https://youtube.com/watch?v=abc123",
            "Should preserve original sourceURL")
        XCTAssertEqual(saved.first?.thumbnailURL, original.thumbnailURL)
        XCTAssertEqual(saved.first?.channelName, original.channelName)
        XCTAssertEqual(saved.first?.videoDescription, original.videoDescription)
        XCTAssertEqual(saved.first?.sourceType, .youtube, "Should preserve original sourceType")

        let lastSource = await mockService.lastSource
        XCTAssertEqual(lastSource, .youtube, "Retranscribe should preserve original telemetry source")
    }

    func testRetranscribePublishesMetadataEditedWhileServiceIsSuspended() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let original = Transcription(
            fileName: "Original meeting", filePath: file.path,
            rawTranscript: "Old transcript", status: .completed,
            sourceType: .meeting, userNotes: "Old notes"
        )
        mockRepo.transcriptions = [original]
        await mockService.configure(
            result: Transcription(
                fileName: "Stale result", rawTranscript: "New transcript", status: .completed
            ))
        let started = expectation(description: "Service suspended")
        let (release, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        await mockService.setTranscribeHook {
            started.fulfill()
            for await _ in release { break }
        }
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)
        viewModel.retranscribe(original)
        await fulfillment(of: [started], timeout: 2)
        let typeID = UUID()
        var edited = original
        edited.userNotes = "Notes saved during STT"
        edited.meetingTypeId = typeID
        edited.fileName = "Renamed during STT"
        edited.isFavorite = true
        try mockRepo.save(edited)
        continuation.yield(())
        try await waitUntil { !self.viewModel.isTranscribing }
        let persisted = try XCTUnwrap(mockRepo.fetch(id: original.id))
        let published = try XCTUnwrap(viewModel.currentTranscription)
        for snapshot in [persisted, published] {
            XCTAssertEqual(snapshot.userNotes, edited.userNotes)
            XCTAssertEqual(snapshot.meetingTypeId, typeID)
            XCTAssertEqual(snapshot.fileName, edited.fileName)
            XCTAssertTrue(snapshot.isFavorite)
            XCTAssertEqual(snapshot.rawTranscript, "New transcript")
        }
    }

    func testRetranscribePreservesMeetingSourceType() async throws {
        let archivedMeeting = try makeArchivedMeetingRecording()
        defer { try? FileManager.default.removeItem(at: archivedMeeting.folderURL) }

        let original = Transcription(
            id: UUID(),
            fileName: "Meeting Apr 5",
            filePath: archivedMeeting.mixedURL.path,
            durationMs: 2_000,
            rawTranscript: "Old meeting transcript",
            status: .completed,
            sourceType: .meeting,
            recoveredFromCrash: true,
            userNotes: "Original decision notes"
        )
        mockRepo.transcriptions = [original]

        let newResult = Transcription(
            fileName: archivedMeeting.mixedURL.lastPathComponent,
            rawTranscript: "Updated meeting transcript",
            status: .completed
        )
        await mockService.configure(result: newResult)

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)

        viewModel.retranscribe(original)

        try await Task.sleep(for: .milliseconds(300))

        XCTAssertEqual(mockRepo.transcriptions.count, 1)
        XCTAssertEqual(mockRepo.transcriptions.first?.sourceType, .meeting)
        XCTAssertEqual(mockRepo.transcriptions.first?.userNotes, "Original decision notes")
        XCTAssertEqual(mockRepo.transcriptions.first?.recoveredFromCrash, true)

        let lastSource = await mockService.lastSource
        XCTAssertEqual(lastSource, .meeting)
        let lastMeetingRecording = await mockService.lastMeetingRecording
        XCTAssertEqual(lastMeetingRecording?.mixedAudioURL, archivedMeeting.mixedURL)
        XCTAssertEqual(lastMeetingRecording?.microphoneAudioURL.lastPathComponent, "microphone-raw.m4a")
        XCTAssertEqual(lastMeetingRecording?.systemAudioURL.lastPathComponent, "system-raw.m4a")
        XCTAssertEqual(lastMeetingRecording?.sourceAlignment.system?.startOffsetMs, 150)
        let lastFileURL = await mockService.lastFileURL
        XCTAssertNil(lastFileURL, "Meeting retranscribe should use transcribeMeeting, not generic file transcription")
    }

    func testRetranscribeMeetingPassesSpeechEngineOverride() async throws {
        let archivedMeeting = try makeArchivedMeetingRecording(
            speechEngine: SpeechEngineSelection(engine: .whisper, language: "ko")
        )
        defer { try? FileManager.default.removeItem(at: archivedMeeting.folderURL) }

        let original = Transcription(
            id: UUID(),
            fileName: "Meeting Apr 5",
            filePath: archivedMeeting.mixedURL.path,
            durationMs: 2_000,
            rawTranscript: "Old meeting transcript",
            status: .completed,
            sourceType: .meeting
        )
        mockRepo.transcriptions = [original]

        let newResult = Transcription(
            fileName: archivedMeeting.mixedURL.lastPathComponent,
            rawTranscript: "Updated meeting transcript",
            status: .completed
        )
        await mockService.configure(result: newResult)

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)

        viewModel.retranscribe(
            original,
            speechEngineOverride: SpeechEngineSelection(engine: .parakeet)
        )

        try await waitUntil { !self.viewModel.isTranscribing }

        let override = await mockService.lastSpeechEngineOverride
        XCTAssertEqual(override, SpeechEngineSelection(engine: .parakeet))
        let lastMeetingRecording = await mockService.lastMeetingRecording
        XCTAssertEqual(lastMeetingRecording?.speechEngine, SpeechEngineSelection(engine: .whisper, language: "ko"))
    }

    func testRetranscribeFilePassesPerRunExactSpeakerSelection() async throws {
        let tmpFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("retranscribe-speakers-\(UUID().uuidString).wav")
        FileManager.default.createFile(atPath: tmpFile.path, contents: Data([0]))
        defer { try? FileManager.default.removeItem(at: tmpFile) }
        let original = Transcription(
            id: UUID(),
            fileName: tmpFile.lastPathComponent,
            filePath: tmpFile.path,
            rawTranscript: "Old",
            status: .completed,
            sourceType: .file
        )
        mockRepo.transcriptions = [original]
        await mockService.configure(result: Transcription(
            fileName: tmpFile.lastPathComponent,
            rawTranscript: "New",
            status: .completed
        ))
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)

        viewModel.retranscribe(original, speakerSelection: .exact(3))
        try await waitUntil { !self.viewModel.isTranscribing }

        let selection = await mockService.lastRetranscriptionSpeakerSelection
        XCTAssertEqual(selection, .exact(3))
    }

    func testRetranscribeMeetingPassesSpeakerSelectionOnlyWithArchivedSystemTrack() async throws {
        let archivedMeeting = try makeArchivedMeetingRecording()
        defer { try? FileManager.default.removeItem(at: archivedMeeting.folderURL) }
        let original = Transcription(
            id: UUID(),
            fileName: "Remote interview",
            filePath: archivedMeeting.mixedURL.path,
            rawTranscript: "Old",
            status: .completed,
            sourceType: .meeting
        )
        mockRepo.transcriptions = [original]
        await mockService.configure(result: Transcription(
            fileName: original.fileName,
            rawTranscript: "New",
            status: .completed,
            sourceType: .meeting
        ))
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)

        XCTAssertTrue(viewModel.canConfigureSpeakersForRetranscription(original))
        viewModel.retranscribe(original, speakerSelection: .exact(2))
        try await waitUntil { !self.viewModel.isTranscribing }

        let selection = await mockService.lastRetranscriptionSpeakerSelection
        XCTAssertEqual(selection, .exact(2))
    }

    func testMeetingSpeakerSelectionIsUnavailableForMixedAudioFallback() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("meeting-no-system-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let mixedURL = folder.appendingPathComponent("meeting-playback.m4a")
        FileManager.default.createFile(atPath: mixedURL.path, contents: Data([0]))
        let original = Transcription(
            fileName: "Legacy meeting",
            filePath: mixedURL.path,
            rawTranscript: "Old",
            status: .completed,
            sourceType: .meeting
        )

        XCTAssertFalse(viewModel.canConfigureSpeakersForRetranscription(original))
    }

    func testRetranscribeProgressSublineUsesSpeechEngineOverride() async throws {
        let suiteName = makeIsolatedDefaultsSuite("TranscriptionViewModelTests-")
        let defaults = UserDefaults(suiteName: suiteName)!
        SpeechEnginePreference.parakeet.save(to: defaults)
        SpeechEnginePreference.saveWhisperModelVariant(
            SpeechEnginePreference.defaultWhisperModelVariant, defaults: defaults)
        viewModel = TranscriptionViewModel(defaults: defaults)
        let expectedSubline =
            "Whisper \(SpeechEnginePreference.friendlyVariantName(SpeechEnginePreference.defaultWhisperModelVariant)) · Local Core ML"

        let tmpFile = FileManager.default.temporaryDirectory.appendingPathComponent(
            "retranscribe-progress-\(UUID().uuidString).mp3")
        FileManager.default.createFile(atPath: tmpFile.path, contents: Data([0]))
        defer { try? FileManager.default.removeItem(at: tmpFile) }

        let original = Transcription(
            fileName: "lecture.mp3",
            filePath: tmpFile.path,
            rawTranscript: "Old transcript",
            status: .completed
        )
        await mockService.configureProgress(phases: [.transcribing(percent: 25)])
        await mockService.configureDelay(milliseconds: 250)
        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)

        viewModel.retranscribe(
            original,
            speechEngineOverride: SpeechEngineSelection(engine: .whisper, language: "ko")
        )

        try await waitUntil {
            self.viewModel.progressSubline == expectedSubline
        }
        let override = await mockService.lastSpeechEngineOverride
        XCTAssertEqual(override, SpeechEngineSelection(engine: .whisper, language: "ko"))

        viewModel.cancelTranscription()
        try await waitUntil { !self.viewModel.isTranscribing }
    }

    private func retranscriptionChoice(
        _ engine: SpeechEnginePreference,
        in option: TranscriptionViewModel.RetranscriptionEngineOption,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> TranscriptionViewModel.RetranscriptionEngineOption.Choice {
        try XCTUnwrap(
            option.choices.first { $0.selection.engine == engine },
            "Missing retranscription choice for \(engine.rawValue)",
            file: file,
            line: line
        )
    }

    func testRetranscriptionEngineOptionUsesCapturedMeetingEngine() throws {
        let archivedMeeting = try makeArchivedMeetingRecording(
            speechEngine: SpeechEngineSelection(engine: .whisper, language: "KO")
        )
        defer { try? FileManager.default.removeItem(at: archivedMeeting.folderURL) }

        viewModel = TranscriptionViewModel(
            isWhisperModelDownloaded: { true },
            isNemotronModelDownloaded: { true }
        )
        let original = Transcription(
            id: UUID(),
            fileName: "Korean Meeting",
            filePath: archivedMeeting.mixedURL.path,
            durationMs: 2_000,
            rawTranscript: "Old meeting transcript",
            status: .completed,
            sourceType: .meeting
        )

        let option = try XCTUnwrap(viewModel.retranscriptionEngineOption(for: original))

        XCTAssertEqual(option.primaryEngine, SpeechEngineSelection(engine: .whisper, language: "ko"))
        XCTAssertEqual(option.choices.map(\.selection.engine), [.whisper, .parakeet, .nemotron, .cohere])
        XCTAssertTrue(try retranscriptionChoice(.whisper, in: option).isPrimary)
        XCTAssertTrue(try retranscriptionChoice(.parakeet, in: option).isAvailable)
        XCTAssertTrue(try retranscriptionChoice(.nemotron, in: option).isAvailable)
        XCTAssertEqual(option.title, "Retranscribe with speech engine")
    }

    func testRetranscriptionEngineOptionMemoizesArchivedEnginePerTranscriptionRevision() throws {
        let archivedMeeting = try makeArchivedMeetingRecording(
            speechEngine: SpeechEngineSelection(engine: .whisper, language: "ko")
        )
        defer { try? FileManager.default.removeItem(at: archivedMeeting.folderURL) }

        viewModel = TranscriptionViewModel(
            isWhisperModelDownloaded: { true },
            isNemotronModelDownloaded: { true }
        )
        var original = Transcription(
            id: UUID(),
            fileName: "Memoized Meeting",
            filePath: archivedMeeting.mixedURL.path,
            durationMs: 2_000,
            rawTranscript: "Old meeting transcript",
            status: .completed,
            sourceType: .meeting,
            updatedAt: Date(timeIntervalSince1970: 1_000)
        )
        XCTAssertEqual(
            try XCTUnwrap(viewModel.retranscriptionEngineOption(for: original)).primaryEngine.engine,
            .whisper
        )

        // View bodies re-evaluate this repeatedly; an unchanged revision must
        // not re-read the archive.
        try MeetingRecordingMetadataStore.save(
            MeetingRecordingMetadata(
                sourceAlignment: MeetingSourceAlignment(meetingOriginHostTime: nil, microphone: nil, system: nil),
                speechEngine: SpeechEngineSelection(engine: .nemotron)
            ),
            folderURL: archivedMeeting.folderURL
        )
        XCTAssertEqual(
            try XCTUnwrap(viewModel.retranscriptionEngineOption(for: original)).primaryEngine.engine,
            .whisper
        )

        original.updatedAt = Date(timeIntervalSince1970: 2_000)
        XCTAssertEqual(
            try XCTUnwrap(viewModel.retranscriptionEngineOption(for: original)).primaryEngine.engine,
            .nemotron
        )
    }

    func testRetranscriptionEngineOptionUsesCurrentSettingsForLegacyMeetingMetadata() throws {
        let suiteName = makeIsolatedDefaultsSuite("TranscriptionViewModelTests-")
        let defaults = UserDefaults(suiteName: suiteName)!
        SpeechEnginePreference.whisper.save(to: defaults)
        SpeechEnginePreference.saveWhisperDefaultLanguage("ja", defaults: defaults)
        SpeechEnginePreference.saveNemotronModelVariant(.english1120, defaults: defaults)
        SpeechEnginePreference.saveParakeetModelVariant(.unified, defaults: defaults)
        viewModel = TranscriptionViewModel(
            defaults: defaults,
            isWhisperModelDownloaded: { true },
            isNemotronModelDownloaded: { true },
            isCohereModelDownloaded: { true }
        )

        let archivedMeeting = try makeArchivedMeetingRecording(speechEngine: nil)
        defer { try? FileManager.default.removeItem(at: archivedMeeting.folderURL) }

        let original = Transcription(
            id: UUID(),
            fileName: "Legacy Meeting",
            filePath: archivedMeeting.mixedURL.path,
            durationMs: 2_000,
            rawTranscript: "Old meeting transcript",
            status: .completed,
            sourceType: .meeting
        )

        let option = try XCTUnwrap(viewModel.retranscriptionEngineOption(for: original))

        XCTAssertEqual(option.primaryEngine, SpeechEngineSelection(engine: .whisper, language: "ja"))
        XCTAssertEqual(option.choices.map(\.selection.engine), [.whisper, .parakeet, .nemotron, .cohere])
        XCTAssertEqual(
            try retranscriptionChoice(.parakeet, in: option).selection,
            SpeechEngineSelection(engine: .parakeet)
        )
        XCTAssertEqual(option.nemotronVariant, .english1120)
        XCTAssertEqual(option.parakeetVariant, .unified)
    }

    func testRetranscriptionEngineOptionUsesRecordedEngineForFileTranscript() throws {
        let suiteName = makeIsolatedDefaultsSuite("TranscriptionViewModelTests-")
        let defaults = UserDefaults(suiteName: suiteName)!
        // Current default is Parakeet — deliberately different from the engine
        // that produced this file, so a leak of the current default would fail.
        SpeechEnginePreference.parakeet.save(to: defaults)
        viewModel = TranscriptionViewModel(
            defaults: defaults,
            isWhisperModelDownloaded: { true },
            isNemotronModelDownloaded: { true },
            isCohereModelDownloaded: { true }
        )

        let tmpFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("retranscribe-engine-cohere-\(UUID().uuidString).mp3")
        FileManager.default.createFile(atPath: tmpFile.path, contents: Data([0]))
        defer { try? FileManager.default.removeItem(at: tmpFile) }

        let original = Transcription(
            id: UUID(),
            fileName: "Cohere File",
            filePath: tmpFile.path,
            durationMs: 2_000,
            rawTranscript: "Old transcript",
            language: "fr",
            status: .completed,
            sourceType: .file,
            engine: SpeechEnginePreference.cohere.rawValue
        )

        let option = try XCTUnwrap(viewModel.retranscriptionEngineOption(for: original))

        XCTAssertEqual(option.primaryEngine, SpeechEngineSelection(engine: .cohere, language: "fr"))
        XCTAssertTrue(option.primaryReflectsTranscriptEngine)
        XCTAssertEqual(option.choices.first?.selection.engine, .cohere)
        XCTAssertTrue(try retranscriptionChoice(.cohere, in: option).isPrimary)
        XCTAssertFalse(try retranscriptionChoice(.parakeet, in: option).isPrimary)
    }

    func testRetranscriptionEngineOptionKeepsCurrentVariantForRecordedParakeet() throws {
        let suiteName = makeIsolatedDefaultsSuite("TranscriptionViewModelTests-")
        let defaults = UserDefaults(suiteName: suiteName)!
        SpeechEnginePreference.parakeet.save(to: defaults)
        // The transcript was made with the Unified build, but the user's current
        // Parakeet build is v2. A rerun resolves the *persisted* variant at run
        // start, so the card must describe v2 (what a rerun loads) — not the
        // recorded Unified build, which the override cannot pin.
        SpeechEnginePreference.saveParakeetModelVariant(.v2, defaults: defaults)
        viewModel = TranscriptionViewModel(
            defaults: defaults,
            isWhisperModelDownloaded: { true },
            isNemotronModelDownloaded: { true }
        )

        let tmpFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("retranscribe-engine-parakeet-\(UUID().uuidString).mp3")
        FileManager.default.createFile(atPath: tmpFile.path, contents: Data([0]))
        defer { try? FileManager.default.removeItem(at: tmpFile) }

        let original = Transcription(
            id: UUID(),
            fileName: "Parakeet File",
            filePath: tmpFile.path,
            durationMs: 2_000,
            rawTranscript: "Old transcript",
            status: .completed,
            sourceType: .file,
            engine: SpeechEnginePreference.parakeet.rawValue,
            engineVariant: ParakeetModelVariant.unified.rawValue
        )

        let option = try XCTUnwrap(viewModel.retranscriptionEngineOption(for: original))

        XCTAssertEqual(option.primaryEngine, SpeechEngineSelection(engine: .parakeet))
        XCTAssertTrue(option.primaryReflectsTranscriptEngine)
        XCTAssertTrue(try retranscriptionChoice(.parakeet, in: option).isPrimary)
        XCTAssertEqual(option.parakeetVariant, .v2)
    }

    func testRetranscriptionEngineOptionFirstTimestampCapableChoiceUsesParakeetTDT() throws {
        let suiteName = makeIsolatedDefaultsSuite("TranscriptionViewModelTests-")
        let defaults = UserDefaults(suiteName: suiteName)!
        SpeechEnginePreference.saveParakeetModelVariant(.v3, defaults: defaults)
        viewModel = TranscriptionViewModel(
            defaults: defaults,
            isWhisperModelDownloaded: { false },
            isNemotronModelDownloaded: { false }
        )

        let tmpFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("retranscribe-timestamps-parakeet-\(UUID().uuidString).mp3")
        FileManager.default.createFile(atPath: tmpFile.path, contents: Data([0]))
        defer { try? FileManager.default.removeItem(at: tmpFile) }

        let original = Transcription(
            id: UUID(),
            fileName: "Cohere Meeting",
            filePath: tmpFile.path,
            durationMs: 2_000,
            rawTranscript: "Old transcript",
            status: .completed,
            sourceType: .meeting,
            engine: SpeechEnginePreference.cohere.rawValue
        )

        let option = try XCTUnwrap(viewModel.retranscriptionEngineOption(for: original))
        let parakeet = try retranscriptionChoice(.parakeet, in: option)
        let expectedParakeet = SpeechEngineCapabilityRegistry.capabilities(for: .parakeet(.v3))

        XCTAssertEqual(parakeet.capabilities, expectedParakeet)
        XCTAssertEqual(
            option.producesWordTimestamps(parakeet.selection),
            expectedParakeet.providesWordTimestamps
        )

        XCTAssertEqual(
            option.firstTimestampCapableChoice?.selection,
            SpeechEngineSelection(engine: .parakeet)
        )
    }

    func testRetranscriptionEngineOptionFirstTimestampCapableChoiceCanUseParakeetUnified() throws {
        let suiteName = makeIsolatedDefaultsSuite("TranscriptionViewModelTests-")
        let defaults = UserDefaults(suiteName: suiteName)!
        SpeechEnginePreference.saveParakeetModelVariant(.unified, defaults: defaults)
        viewModel = TranscriptionViewModel(
            defaults: defaults,
            isWhisperModelDownloaded: { true },
            isNemotronModelDownloaded: { false }
        )

        let tmpFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("retranscribe-timestamps-unified-\(UUID().uuidString).mp3")
        FileManager.default.createFile(atPath: tmpFile.path, contents: Data([0]))
        defer { try? FileManager.default.removeItem(at: tmpFile) }

        let original = Transcription(
            id: UUID(),
            fileName: "Unified Meeting",
            filePath: tmpFile.path,
            durationMs: 2_000,
            rawTranscript: "Old transcript",
            status: .completed,
            sourceType: .meeting,
            engine: SpeechEnginePreference.parakeet.rawValue,
            engineVariant: ParakeetModelVariant.unified.rawValue
        )

        let option = try XCTUnwrap(viewModel.retranscriptionEngineOption(for: original))
        let parakeet = try retranscriptionChoice(.parakeet, in: option)
        let whisper = try retranscriptionChoice(.whisper, in: option)
        let whisperVariant = try XCTUnwrap(
            WhisperModelVariant.normalize(SpeechEnginePreference.defaultWhisperModelVariant)
        )
        let expectedParakeet = SpeechEngineCapabilityRegistry.capabilities(for: .parakeet(.unified))
        let expectedWhisper = SpeechEngineCapabilityRegistry.capabilities(for: .whisper(whisperVariant))

        XCTAssertEqual(parakeet.capabilities, expectedParakeet)
        XCTAssertEqual(whisper.capabilities, expectedWhisper)
        XCTAssertEqual(
            option.producesWordTimestamps(parakeet.selection),
            expectedParakeet.providesWordTimestamps
        )
        XCTAssertEqual(
            option.producesWordTimestamps(whisper.selection),
            expectedWhisper.providesWordTimestamps
        )
        XCTAssertTrue(expectedParakeet.providesWordTimestamps)
        XCTAssertTrue(expectedWhisper.providesWordTimestamps)
        XCTAssertEqual(
            option.firstTimestampCapableChoice?.selection,
            SpeechEngineSelection(engine: .parakeet)
        )
    }

    func testRetranscriptionEngineOptionChoicesCarryRegistryTimestampCapabilities() throws {
        let suiteName = makeIsolatedDefaultsSuite("TranscriptionViewModelTests-")
        let defaults = UserDefaults(suiteName: suiteName)!
        SpeechEnginePreference.saveParakeetModelVariant(.unified, defaults: defaults)
        SpeechEnginePreference.saveNemotronModelVariant(.english1120, defaults: defaults)
        SpeechEnginePreference.saveWhisperModelVariant(
            SpeechEnginePreference.defaultWhisperModelVariant,
            defaults: defaults
        )
        SpeechEnginePreference.saveCohereModelVariant(.transcribe2Nano, defaults: defaults)
        viewModel = TranscriptionViewModel(
            defaults: defaults,
            isWhisperModelDownloaded: { true },
            isNemotronModelDownloaded: { true },
            isCohereModelDownloaded: { true }
        )

        let tmpFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("retranscribe-timestamps-registry-\(UUID().uuidString).mp3")
        FileManager.default.createFile(atPath: tmpFile.path, contents: Data([0]))
        defer { try? FileManager.default.removeItem(at: tmpFile) }

        let original = Transcription(
            id: UUID(),
            fileName: "Cohere Meeting",
            filePath: tmpFile.path,
            durationMs: 2_000,
            rawTranscript: "Old transcript",
            status: .completed,
            sourceType: .meeting,
            engine: SpeechEnginePreference.cohere.rawValue
        )

        let option = try XCTUnwrap(viewModel.retranscriptionEngineOption(for: original))
        let parakeet = try retranscriptionChoice(.parakeet, in: option)
        let nemotron = try retranscriptionChoice(.nemotron, in: option)
        let whisper = try retranscriptionChoice(.whisper, in: option)
        let cohere = try retranscriptionChoice(.cohere, in: option)
        let whisperVariant = try XCTUnwrap(
            WhisperModelVariant.normalize(SpeechEnginePreference.defaultWhisperModelVariant)
        )

        XCTAssertEqual(
            parakeet.capabilities,
            SpeechEngineCapabilityRegistry.capabilities(for: .parakeet(.unified))
        )
        XCTAssertEqual(
            nemotron.capabilities,
            SpeechEngineCapabilityRegistry.capabilities(for: .nemotron(.english1120))
        )
        XCTAssertEqual(
            whisper.capabilities,
            SpeechEngineCapabilityRegistry.capabilities(for: .whisper(whisperVariant))
        )
        XCTAssertEqual(
            cohere.capabilities,
            SpeechEngineCapabilityRegistry.capabilities(for: .cohere(.transcribe2Nano))
        )
        XCTAssertEqual(option.cohereVariant, .transcribe2Nano)
        XCTAssertTrue(option.producesWordTimestamps(cohere.selection))
        XCTAssertEqual(
            option.producesWordTimestamps(parakeet.selection),
            parakeet.capabilities.providesWordTimestamps
        )
        XCTAssertEqual(
            option.producesWordTimestamps(nemotron.selection),
            nemotron.capabilities.providesWordTimestamps
        )
        XCTAssertEqual(
            option.producesWordTimestamps(whisper.selection),
            whisper.capabilities.providesWordTimestamps
        )
        XCTAssertEqual(
            option.producesWordTimestamps(cohere.selection),
            cohere.capabilities.providesWordTimestamps
        )
        // Cohere is the transcript's engine, so it is listed first, and Nano
        // emits word timestamps, so a timestamped rerun can stay on Cohere.
        // The 03-2026 case, which skips Cohere, is covered below.
        XCTAssertEqual(
            option.firstTimestampCapableChoice?.selection.engine,
            .cohere
        )
    }

    func testRetranscriptionEngineOptionFirstTimestampCapableChoiceUsesUnifiedWhenOtherTimestampEnginesAreUnavailable()
        throws
    {
        let suiteName = makeIsolatedDefaultsSuite("TranscriptionViewModelTests-")
        let defaults = UserDefaults(suiteName: suiteName)!
        SpeechEnginePreference.saveParakeetModelVariant(.unified, defaults: defaults)
        SpeechEnginePreference.saveCohereModelVariant(.march2026, defaults: defaults)
        viewModel = TranscriptionViewModel(
            defaults: defaults,
            isWhisperModelDownloaded: { false },
            isNemotronModelDownloaded: { false },
            isCohereModelDownloaded: { true }
        )

        let tmpFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("retranscribe-timestamps-none-\(UUID().uuidString).mp3")
        FileManager.default.createFile(atPath: tmpFile.path, contents: Data([0]))
        defer { try? FileManager.default.removeItem(at: tmpFile) }

        let original = Transcription(
            id: UUID(),
            fileName: "Wordless Meeting",
            filePath: tmpFile.path,
            durationMs: 2_000,
            rawTranscript: "Old transcript",
            status: .completed,
            sourceType: .meeting,
            engine: SpeechEnginePreference.cohere.rawValue
        )

        let option = try XCTUnwrap(viewModel.retranscriptionEngineOption(for: original))
        let parakeet = try retranscriptionChoice(.parakeet, in: option)
        let cohere = try retranscriptionChoice(.cohere, in: option)

        XCTAssertEqual(
            parakeet.capabilities,
            SpeechEngineCapabilityRegistry.capabilities(for: .parakeet(.unified))
        )
        XCTAssertEqual(
            cohere.capabilities,
            SpeechEngineCapabilityRegistry.capabilities(for: .cohere(.march2026))
        )
        XCTAssertTrue(parakeet.capabilities.providesWordTimestamps)
        XCTAssertFalse(cohere.capabilities.providesWordTimestamps)

        XCTAssertEqual(
            option.firstTimestampCapableChoice?.selection,
            SpeechEngineSelection(engine: .parakeet)
        )
    }

    func testRetranscriptionEngineOptionFallsBackToFinalRouteForLegacyFileTranscript() throws {
        let suiteName = makeIsolatedDefaultsSuite("TranscriptionViewModelTests-")
        let defaults = UserDefaults(suiteName: suiteName)!
        SpeechEnginePreference.parakeet.save(to: defaults)
        SpeechEnginePreference.saveFinalTranscriptionOverride(.whisper, defaults: defaults)
        SpeechEnginePreference.saveWhisperDefaultLanguage("ko", defaults: defaults)
        viewModel = TranscriptionViewModel(
            defaults: defaults,
            isWhisperModelDownloaded: { true },
            isNemotronModelDownloaded: { true }
        )

        let tmpFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("retranscribe-engine-legacy-\(UUID().uuidString).mp3")
        FileManager.default.createFile(atPath: tmpFile.path, contents: Data([0]))
        defer { try? FileManager.default.removeItem(at: tmpFile) }

        // Pre-attribution row: no engine recorded, so the menu falls back to the
        // user's current final route and badges it "Current", not "Original".
        let original = Transcription(
            id: UUID(),
            fileName: "Legacy File",
            filePath: tmpFile.path,
            durationMs: 2_000,
            rawTranscript: "Old transcript",
            status: .completed,
            sourceType: .file
        )

        let option = try XCTUnwrap(viewModel.retranscriptionEngineOption(for: original))

        XCTAssertEqual(option.primaryEngine, SpeechEngineSelection(engine: .whisper, language: "ko"))
        XCTAssertFalse(option.primaryReflectsTranscriptEngine)
        XCTAssertTrue(try retranscriptionChoice(.whisper, in: option).isPrimary)
    }

    func testRetranscriptionEngineOptionIncludesNemotronButDisablesItWhenMissing() throws {
        let archivedMeeting = try makeArchivedMeetingRecording(
            speechEngine: SpeechEngineSelection(engine: .parakeet)
        )
        defer { try? FileManager.default.removeItem(at: archivedMeeting.folderURL) }

        viewModel = TranscriptionViewModel(
            isWhisperModelDownloaded: { true },
            isNemotronModelDownloaded: { false }
        )
        let original = Transcription(
            id: UUID(),
            fileName: "English Meeting",
            filePath: archivedMeeting.mixedURL.path,
            durationMs: 2_000,
            rawTranscript: "Old meeting transcript",
            status: .completed,
            sourceType: .meeting
        )

        let option = try XCTUnwrap(viewModel.retranscriptionEngineOption(for: original))

        XCTAssertEqual(option.choices.map(\.selection.engine), [.parakeet, .nemotron, .whisper, .cohere])
        XCTAssertTrue(try retranscriptionChoice(.parakeet, in: option).isPrimary)
        XCTAssertTrue(try retranscriptionChoice(.whisper, in: option).isAvailable)
        let nemotron = try retranscriptionChoice(.nemotron, in: option)
        XCTAssertFalse(nemotron.isAvailable)
        XCTAssertEqual(
            nemotron.unavailableReason,
            "Download the Nemotron model in Settings before trying Nemotron."
        )
    }

    func testRetranscriptionEngineOptionIncludesNemotronWhenDownloaded() throws {
        let archivedMeeting = try makeArchivedMeetingRecording(
            speechEngine: SpeechEngineSelection(engine: .parakeet)
        )
        defer { try? FileManager.default.removeItem(at: archivedMeeting.folderURL) }

        viewModel = TranscriptionViewModel(
            isWhisperModelDownloaded: { true },
            isNemotronModelDownloaded: { true }
        )
        let original = Transcription(
            id: UUID(),
            fileName: "English Meeting",
            filePath: archivedMeeting.mixedURL.path,
            durationMs: 2_000,
            rawTranscript: "Old meeting transcript",
            status: .completed,
            sourceType: .meeting
        )

        let option = try XCTUnwrap(viewModel.retranscriptionEngineOption(for: original))

        XCTAssertEqual(option.choices.map(\.selection.engine), [.parakeet, .nemotron, .whisper, .cohere])
        XCTAssertTrue(try retranscriptionChoice(.nemotron, in: option).isAvailable)
        XCTAssertNil(try retranscriptionChoice(.nemotron, in: option).unavailableReason)
        XCTAssertTrue(try retranscriptionChoice(.whisper, in: option).isAvailable)
    }

    func testRetranscriptionEngineOptionAdvisesColdWhisperSwitch() throws {
        let suiteName = makeIsolatedDefaultsSuite("TranscriptionViewModelTests-")
        let defaults = UserDefaults(suiteName: suiteName)!
        SpeechEnginePreference.parakeet.save(to: defaults)
        SpeechEnginePreference.saveWhisperModelVariant(
            SpeechEnginePreference.defaultWhisperModelVariant,
            defaults: defaults
        )
        viewModel = TranscriptionViewModel(
            defaults: defaults,
            isWhisperModelDownloaded: { true },
            isNemotronModelDownloaded: { true }
        )

        let tmpFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("retranscribe-engine-cold-whisper-\(UUID().uuidString).mp3")
        FileManager.default.createFile(atPath: tmpFile.path, contents: Data([0]))
        defer { try? FileManager.default.removeItem(at: tmpFile) }

        let original = Transcription(
            id: UUID(),
            fileName: "Audio File",
            filePath: tmpFile.path,
            durationMs: 2_000,
            rawTranscript: "Old transcript",
            status: .completed,
            sourceType: .file
        )

        let option = try XCTUnwrap(viewModel.retranscriptionEngineOption(for: original))
        let whisper = try retranscriptionChoice(.whisper, in: option)

        XCTAssertTrue(whisper.isAvailable)
        XCTAssertNil(whisper.unavailableReason)
        XCTAssertEqual(
            whisper.advisory,
            "First run may spend a few minutes preparing this Whisper model."
        )
    }

    func testRetranscriptionEngineOptionDisablesMissingWhisperModel() throws {
        let archivedMeeting = try makeArchivedMeetingRecording(
            speechEngine: SpeechEngineSelection(engine: .nemotron)
        )
        defer { try? FileManager.default.removeItem(at: archivedMeeting.folderURL) }

        viewModel = TranscriptionViewModel(
            isWhisperModelDownloaded: { false },
            isNemotronModelDownloaded: { true }
        )
        let original = Transcription(
            id: UUID(),
            fileName: "English Meeting",
            filePath: archivedMeeting.mixedURL.path,
            durationMs: 2_000,
            rawTranscript: "Old meeting transcript",
            status: .completed,
            sourceType: .meeting
        )

        let option = try XCTUnwrap(viewModel.retranscriptionEngineOption(for: original))

        XCTAssertEqual(option.choices.map(\.selection.engine), [.nemotron, .parakeet, .whisper, .cohere])
        XCTAssertTrue(try retranscriptionChoice(.nemotron, in: option).isPrimary)
        let whisper = try retranscriptionChoice(.whisper, in: option)
        XCTAssertFalse(whisper.isAvailable)
        XCTAssertEqual(
            whisper.unavailableReason,
            "Download the Whisper model in Settings before trying Whisper."
        )
        XCTAssertNil(whisper.advisory)
        XCTAssertTrue(try retranscriptionChoice(.parakeet, in: option).isAvailable)
    }

    func testRetranscriptionEngineOptionAvailableForYouTubeSource() throws {
        let suiteName = makeIsolatedDefaultsSuite("TranscriptionViewModelTests-")
        let defaults = UserDefaults(suiteName: suiteName)!
        SpeechEnginePreference.parakeet.save(to: defaults)
        SpeechEnginePreference.saveNemotronDefaultLanguage("en_US", defaults: defaults)
        viewModel = TranscriptionViewModel(
            defaults: defaults,
            isWhisperModelDownloaded: { true },
            isNemotronModelDownloaded: { true }
        )

        let tmpFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("retranscribe-engine-youtube-\(UUID().uuidString).mp3")
        FileManager.default.createFile(atPath: tmpFile.path, contents: Data([0]))
        defer { try? FileManager.default.removeItem(at: tmpFile) }

        let original = Transcription(
            id: UUID(),
            fileName: "YouTube Talk",
            filePath: tmpFile.path,
            durationMs: 2_000,
            rawTranscript: "Old transcript",
            status: .completed,
            sourceType: .youtube
        )

        let option = try XCTUnwrap(viewModel.retranscriptionEngineOption(for: original))

        XCTAssertEqual(option.primaryEngine, SpeechEngineSelection(engine: .parakeet))
        XCTAssertEqual(option.choices.map(\.selection.engine), [.parakeet, .nemotron, .whisper, .cohere])
        XCTAssertEqual(
            try retranscriptionChoice(.nemotron, in: option).selection,
            SpeechEngineSelection(engine: .nemotron, language: "en-US")
        )
        XCTAssertTrue(try retranscriptionChoice(.nemotron, in: option).isAvailable)
        XCTAssertTrue(try retranscriptionChoice(.whisper, in: option).isAvailable)
    }

    func testRetranscriptionEngineOptionAvailableForFileSource() throws {
        let suiteName = makeIsolatedDefaultsSuite("TranscriptionViewModelTests-")
        let defaults = UserDefaults(suiteName: suiteName)!
        SpeechEnginePreference.whisper.save(to: defaults)
        SpeechEnginePreference.saveWhisperDefaultLanguage("ko", defaults: defaults)
        viewModel = TranscriptionViewModel(
            defaults: defaults,
            isWhisperModelDownloaded: { true },
            isNemotronModelDownloaded: { true }
        )

        let tmpFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("retranscribe-engine-file-\(UUID().uuidString).mp3")
        FileManager.default.createFile(atPath: tmpFile.path, contents: Data([0]))
        defer { try? FileManager.default.removeItem(at: tmpFile) }

        let original = Transcription(
            id: UUID(),
            fileName: "Audio File",
            filePath: tmpFile.path,
            durationMs: 2_000,
            rawTranscript: "Old transcript",
            status: .completed,
            sourceType: .file
        )

        let option = try XCTUnwrap(viewModel.retranscriptionEngineOption(for: original))

        XCTAssertEqual(option.primaryEngine, SpeechEngineSelection(engine: .whisper, language: "ko"))
        XCTAssertEqual(option.choices.map(\.selection.engine), [.whisper, .parakeet, .nemotron, .cohere])
        XCTAssertEqual(
            try retranscriptionChoice(.parakeet, in: option).selection,
            SpeechEngineSelection(engine: .parakeet)
        )
        XCTAssertTrue(try retranscriptionChoice(.nemotron, in: option).isAvailable)
    }

    func testRetranscriptionCohereChoiceCarriesStoredLanguage() throws {
        // Cohere has no auto-detect and the engine defaults to English, so the
        // retranscription choice must carry the persisted picker language —
        // otherwise a non-English Cohere user gets silently English output.
        let suiteName = makeIsolatedDefaultsSuite("TranscriptionViewModelTests-")
        let defaults = UserDefaults(suiteName: suiteName)!
        SpeechEnginePreference.parakeet.save(to: defaults)
        SpeechEnginePreference.saveCohereDefaultLanguage("fr", defaults: defaults)
        viewModel = TranscriptionViewModel(
            defaults: defaults,
            isWhisperModelDownloaded: { true },
            isNemotronModelDownloaded: { true }
        )

        let tmpFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("retranscribe-engine-cohere-lang-\(UUID().uuidString).mp3")
        FileManager.default.createFile(atPath: tmpFile.path, contents: Data([0]))
        defer { try? FileManager.default.removeItem(at: tmpFile) }

        let original = Transcription(
            id: UUID(),
            fileName: "Audio File",
            filePath: tmpFile.path,
            durationMs: 2_000,
            rawTranscript: "Old transcript",
            status: .completed,
            sourceType: .file
        )

        let option = try XCTUnwrap(viewModel.retranscriptionEngineOption(for: original))
        XCTAssertEqual(
            try retranscriptionChoice(.cohere, in: option).selection,
            SpeechEngineSelection(engine: .cohere, language: "fr")
        )
    }

    func testRetranscriptionEngineOptionDisablesMissingCohereModel() throws {
        let suiteName = makeIsolatedDefaultsSuite("TranscriptionViewModelTests-")
        let defaults = UserDefaults(suiteName: suiteName)!
        SpeechEnginePreference.parakeet.save(to: defaults)
        // Pinned: the unset default depends on the Mac's memory.
        SpeechEnginePreference.saveCohereModelVariant(.march2026, defaults: defaults)
        viewModel = TranscriptionViewModel(
            defaults: defaults,
            isWhisperModelDownloaded: { true },
            isNemotronModelDownloaded: { true },
            isCohereModelDownloaded: { false }
        )

        let tmpFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("retranscribe-engine-cohere-missing-\(UUID().uuidString).mp3")
        FileManager.default.createFile(atPath: tmpFile.path, contents: Data([0]))
        defer { try? FileManager.default.removeItem(at: tmpFile) }

        let original = Transcription(
            id: UUID(),
            fileName: "Audio File",
            filePath: tmpFile.path,
            durationMs: 2_000,
            rawTranscript: "Old transcript",
            status: .completed,
            sourceType: .file
        )

        let option = try XCTUnwrap(viewModel.retranscriptionEngineOption(for: original))
        let cohere = try retranscriptionChoice(.cohere, in: option)
        XCTAssertFalse(cohere.isAvailable)
        XCTAssertEqual(
            cohere.unavailableReason,
            "Download Cohere Transcribe 03-2026 in Settings before trying Cohere."
        )
    }

    func testRetranscriptionEngineOptionNilWhenFileMissing() {
        viewModel = TranscriptionViewModel(isWhisperModelDownloaded: { true })
        let original = Transcription(
            id: UUID(),
            fileName: "Vanished",
            filePath: "/tmp/does-not-exist-\(UUID().uuidString).mp3",
            rawTranscript: "Old transcript",
            status: .completed,
            sourceType: .youtube
        )

        XCTAssertNil(viewModel.retranscriptionEngineOption(for: original))
    }

    func testRetranscribeMeetingFallsBackToMixedAudioWhenArchivedMetadataIsMissing() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("retranscribe-meeting-fallback-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        let tmpFile = tmpDir.appendingPathComponent("meeting-playback.m4a")
        FileManager.default.createFile(atPath: tmpFile.path, contents: Data([0]))
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let original = Transcription(
            id: UUID(),
            fileName: "Meeting Apr 5",
            filePath: tmpFile.path,
            rawTranscript: "Old meeting transcript",
            status: .completed,
            sourceType: .meeting
        )
        mockRepo.transcriptions = [original]

        let newResult = Transcription(
            fileName: tmpFile.lastPathComponent,
            rawTranscript: "Updated meeting transcript",
            status: .completed
        )
        await mockService.configure(result: newResult)

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)

        viewModel.retranscribe(original)

        try await Task.sleep(for: .milliseconds(300))

        let lastSource = await mockService.lastSource
        XCTAssertEqual(lastSource, .meeting)
        let lastMeetingRecording = await mockService.lastMeetingRecording
        XCTAssertNil(lastMeetingRecording)
        let lastFileURL = await mockService.lastFileURL
        XCTAssertEqual(lastFileURL, tmpFile)
    }

    func testRetranscribeMeetingFallsBackToMixedAudioWhenArchivedSourceFileIsMissing() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("retranscribe-meeting-missing-source-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let mixedURL = tmpDir.appendingPathComponent("meeting-playback.m4a")
        FileManager.default.createFile(atPath: mixedURL.path, contents: Data([0]))
        try MeetingRecordingMetadataStore.save(
            MeetingRecordingMetadata(
                sourceAlignment: MeetingSourceAlignment(
                    meetingOriginHostTime: nil,
                    microphone: .init(
                        firstHostTime: nil,
                        lastHostTime: nil,
                        startOffsetMs: 0,
                        writtenFrameCount: 24_000,
                        sampleRate: 48_000
                    ),
                    system: .init(
                        firstHostTime: nil,
                        lastHostTime: nil,
                        startOffsetMs: 150,
                        writtenFrameCount: 24_000,
                        sampleRate: 48_000
                    )
                )
            ),
            folderURL: tmpDir
        )

        let original = Transcription(
            id: UUID(),
            fileName: "Meeting Apr 5",
            filePath: mixedURL.path,
            rawTranscript: "Old meeting transcript",
            status: .completed,
            sourceType: .meeting
        )
        mockRepo.transcriptions = [original]

        let newResult = Transcription(
            fileName: mixedURL.lastPathComponent,
            rawTranscript: "Updated meeting transcript",
            status: .completed
        )
        await mockService.configure(result: newResult)

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)

        viewModel.retranscribe(original)

        try await Task.sleep(for: .milliseconds(300))

        let lastSource = await mockService.lastSource
        XCTAssertEqual(lastSource, .meeting)
        let lastMeetingRecording = await mockService.lastMeetingRecording
        XCTAssertNil(lastMeetingRecording)
        let lastFileURL = await mockService.lastFileURL
        XCTAssertEqual(lastFileURL, mixedURL)
    }

    func testRetranscribeDoesNothingWhenFileIsMissing() async throws {
        let original = Transcription(
            fileName: "gone.mp3",
            filePath: "/tmp/nonexistent-\(UUID()).mp3",
            rawTranscript: "Old transcript",
            status: .completed
        )
        mockRepo.transcriptions = [original]

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)

        viewModel.retranscribe(original)

        try await Task.sleep(for: .milliseconds(100))

        // Should not start transcription at all
        XCTAssertFalse(viewModel.isTranscribing)
        let callCount = await mockService.transcribeCallCount
        XCTAssertEqual(callCount, 0, "Should not call transcribe when file is missing")
        XCTAssertTrue(mockRepo.deleteCalledWith.isEmpty, "Should not delete anything")
    }

    func testRetranscribeSkipsAutoRunPromptsButRegeneratesKnowledgeCard() async throws {
        let tmpFile = FileManager.default.temporaryDirectory.appendingPathComponent(
            "retranscribe-no-autorun-\(UUID().uuidString).mp3")
        FileManager.default.createFile(atPath: tmpFile.path, contents: Data([0]))
        defer { try? FileManager.default.removeItem(at: tmpFile) }

        let original = Transcription(
            fileName: "lecture.mp3",
            filePath: tmpFile.path,
            rawTranscript: "Old transcript",
            status: .completed
        )
        mockRepo.transcriptions = [original]

        let longTranscript = String(repeating: "Long transcript ", count: 50)
        let newResult = Transcription(
            fileName: tmpFile.lastPathComponent,
            rawTranscript: longTranscript,
            status: .completed
        )
        await mockService.configure(result: newResult)

        let llm = MockLLMService()
        let promptRepo = MockPromptRepository()
        promptRepo.prompts = Prompt.builtInPrompts()
        XCTAssertTrue(
            promptRepo.prompts.contains(where: { $0.isAutoRun }),
            "Test fixture must include at least one auto-run prompt for this regression to be meaningful")
        let promptResultsVM = PromptResultsViewModel()
        let cardGenerator = RetranscriptionCardGenerator()
        promptResultsVM.configure(
            llmService: llm,
            promptRepo: promptRepo,
            promptResultRepo: mockPromptResultRepo,
            cardGenerator: cardGenerator
        )

        viewModel.configure(
            transcriptionService: mockService,
            transcriptionRepo: mockRepo,
            llmService: llm,
            promptResultRepo: mockPromptResultRepo,
            promptResultsViewModel: promptResultsVM
        )

        viewModel.retranscribe(original)

        try await waitUntil { !self.viewModel.isTranscribing }
        // Drain any pending main-actor work that the retranscribe completion path posts.
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertTrue(
            promptResultsVM.pendingGenerations.isEmpty,
            "Retranscribe must not auto-queue prompt generations — that would duplicate existing tabs")
        XCTAssertEqual(
            llm.summarizeCallCount, 0,
            "Retranscribe must not invoke the LLM service via auto-run")
        var generatedIDs: [UUID] = []
        for _ in 0..<20 {
            generatedIDs = await cardGenerator.transcriptionIDs
            if !generatedIDs.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(generatedIDs, [original.id])
    }

    func testFreshTranscribeStillFiresAutoRunPromptsForShortTranscript() async throws {
        let shortTranscript = "brief but important"
        let result = Transcription(
            fileName: "audio.mp3",
            rawTranscript: shortTranscript,
            status: .completed
        )
        await mockService.configure(result: result)

        let llm = MockLLMService()
        llm.streamTokens = ["ok"]
        let promptRepo = MockPromptRepository()
        promptRepo.prompts = Prompt.builtInPrompts()
        let promptResultsVM = PromptResultsViewModel()
        promptResultsVM.configure(
            llmService: llm,
            promptRepo: promptRepo,
            promptResultRepo: mockPromptResultRepo
        )

        viewModel.configure(
            transcriptionService: mockService,
            transcriptionRepo: mockRepo,
            llmService: llm,
            promptResultRepo: mockPromptResultRepo,
            promptResultsViewModel: promptResultsVM
        )

        viewModel.transcribeFile(url: URL(fileURLWithPath: "/tmp/audio.mp3"))

        try await waitUntil { !self.viewModel.isTranscribing }
        try await waitUntil { llm.summarizeCallCount > 0 }

        XCTAssertGreaterThan(
            llm.summarizeCallCount, 0,
            "Fresh transcribe must still fire auto-run prompts")
    }

    func testAutoRunPromptsUseRichTranscriptContextByDefault() {
        let suite = makeIsolatedDefaultsSuite("test.transcription.context.")
        let defaults = UserDefaults(suiteName: suite)!
        viewModel = TranscriptionViewModel(defaults: defaults)

        let llm = MockLLMService()
        llm.streamDelayNs = 1_000_000_000
        let promptRepo = MockPromptRepository()
        promptRepo.prompts = Prompt.builtInPrompts()
        let promptResultsVM = PromptResultsViewModel()
        promptResultsVM.configure(
            llmService: llm,
            promptRepo: promptRepo,
            promptResultRepo: mockPromptResultRepo
        )
        viewModel.configure(
            transcriptionService: mockService,
            transcriptionRepo: mockRepo,
            llmService: llm,
            promptResultRepo: mockPromptResultRepo,
            promptResultsViewModel: promptResultsVM
        )
        let transcription = Transcription(
            fileName: "meeting.wav",
            rawTranscript: "Hello there. Thanks.",
            cleanTranscript: "Hello there. Thanks.",
            wordTimestamps: [
                WordTimestamp(word: "Hello", startMs: 0, endMs: 400, confidence: 0.99, speakerId: "microphone"),
                WordTimestamp(word: "there.", startMs: 450, endMs: 900, confidence: 0.98, speakerId: "microphone"),
                WordTimestamp(word: "Thanks.", startMs: 2_000, endMs: 2_400, confidence: 0.97, speakerId: "system"),
            ],
            speakers: [
                SpeakerInfo(id: "microphone", label: "Me"),
                SpeakerInfo(id: "system", label: "Others"),
            ],
            status: .completed,
            sourceType: .meeting
        )

        viewModel.presentCompletedTranscription(transcription, autoSave: false)

        XCTAssertEqual(
            promptResultsVM.pendingGenerations.first?.transcript,
            """
            [0:00] Me: Hello there.
            [0:02] Others: Thanks.
            """
        )
    }

    func testMeetingAutoRunReceivesPersistedMeetingTypeForPolicyResolution() {
        let meetingTypeID = UUID()
        let prompt = Prompt(
            name: "Typed auto-note",
            content: "Summarize this meeting.",
            category: .result,
            isVisible: true,
            isAutoRun: false
        )
        let promptRepo = MockPromptRepository()
        promptRepo.prompts = [prompt]
        let policies = MockPromptMeetingPolicyRepository()
        policies.policiesByPromptID[prompt.id] = [
            .allMeetings(promptId: prompt.id, isAvailable: false, isAutoRun: false),
            .meetingType(
                promptId: prompt.id,
                meetingTypeId: meetingTypeID,
                isAvailable: true,
                isAutoRun: true
            ),
        ]
        let llm = MockLLMService()
        llm.streamDelayNs = 1_000_000_000
        let promptResultsVM = PromptResultsViewModel()
        promptResultsVM.configure(
            llmService: llm,
            promptRepo: promptRepo,
            promptResultRepo: mockPromptResultRepo,
            promptMeetingPolicyRepository: policies
        )
        viewModel.configure(
            transcriptionService: mockService,
            transcriptionRepo: mockRepo,
            llmService: llm,
            promptResultRepo: mockPromptResultRepo,
            promptResultsViewModel: promptResultsVM
        )
        let transcription = Transcription(
            fileName: "typed-meeting.m4a",
            rawTranscript: "A completed typed meeting.",
            status: .completed,
            sourceType: .meeting,
            meetingTypeId: meetingTypeID
        )

        viewModel.presentCompletedTranscription(transcription, autoSave: false)

        XCTAssertEqual(promptResultsVM.pendingGenerations.map(\.promptName), [prompt.name])
    }

    func testAutoRunPromptsUsePlainTranscriptContextWhenConfigured() {
        let suite = makeIsolatedDefaultsSuite("test.transcription.context.")
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(
            TranscriptAIContextMode.plainTranscript.rawValue,
            forKey: UserDefaultsAppRuntimePreferences.transcriptAIContextModeKey
        )
        viewModel = TranscriptionViewModel(defaults: defaults)

        let llm = MockLLMService()
        llm.streamDelayNs = 1_000_000_000
        let promptRepo = MockPromptRepository()
        promptRepo.prompts = Prompt.builtInPrompts()
        let promptResultsVM = PromptResultsViewModel()
        promptResultsVM.configure(
            llmService: llm,
            promptRepo: promptRepo,
            promptResultRepo: mockPromptResultRepo
        )
        viewModel.configure(
            transcriptionService: mockService,
            transcriptionRepo: mockRepo,
            llmService: llm,
            promptResultRepo: mockPromptResultRepo,
            promptResultsViewModel: promptResultsVM
        )
        let transcription = Transcription(
            fileName: "meeting.wav",
            rawTranscript: "Hello there. Thanks.",
            cleanTranscript: "Hello there. Thanks.",
            wordTimestamps: [
                WordTimestamp(word: "Hello", startMs: 0, endMs: 400, confidence: 0.99, speakerId: "microphone"),
                WordTimestamp(word: "there.", startMs: 450, endMs: 900, confidence: 0.98, speakerId: "microphone"),
                WordTimestamp(word: "Thanks.", startMs: 2_000, endMs: 2_400, confidence: 0.97, speakerId: "system"),
            ],
            speakers: [
                SpeakerInfo(id: "microphone", label: "Me"),
                SpeakerInfo(id: "system", label: "Others"),
            ],
            status: .completed,
            sourceType: .meeting
        )

        viewModel.presentCompletedTranscription(transcription, autoSave: false)

        XCTAssertEqual(promptResultsVM.pendingGenerations.first?.transcript, "Hello there. Thanks.")
    }

    func testRetranscribeFailureLeavesOriginalIntact() async throws {
        let tmpFile = FileManager.default.temporaryDirectory.appendingPathComponent("retranscribe-fail-test.mp3")
        FileManager.default.createFile(atPath: tmpFile.path, contents: Data([0]))
        defer { try? FileManager.default.removeItem(at: tmpFile) }

        let original = Transcription(
            fileName: "lecture.mp3",
            filePath: tmpFile.path,
            rawTranscript: "Old transcript",
            status: .completed
        )
        mockRepo.transcriptions = [original]

        await mockService.configure(
            error: NSError(
                domain: "test", code: 1,
                userInfo: [
                    NSLocalizedDescriptionKey: "STT engine failed"
                ]))

        viewModel.configure(transcriptionService: mockService, transcriptionRepo: mockRepo)

        viewModel.retranscribe(original)

        try await Task.sleep(for: .milliseconds(300))

        // Original should NOT be deleted on failure
        XCTAssertTrue(
            mockRepo.deleteCalledWith.isEmpty,
            "Original should not be deleted when retranscribe fails")
        XCTAssertEqual(mockRepo.transcriptions.count, 1, "Original should still exist")
        XCTAssertEqual(mockRepo.transcriptions.first?.id, original.id)
    }

    private func makeArchivedMeetingRecording(
        speechEngine: SpeechEngineSelection? = SpeechEngineSelection(engine: .parakeet)
    ) throws -> (folderURL: URL, mixedURL: URL) {
        let folderURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("meeting-archive-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)

        let mixedURL = folderURL.appendingPathComponent("meeting-playback.m4a")
        let microphoneURL = folderURL.appendingPathComponent("microphone-raw.m4a")
        let systemURL = folderURL.appendingPathComponent("system-raw.m4a")
        FileManager.default.createFile(atPath: mixedURL.path, contents: Data([0]))
        FileManager.default.createFile(atPath: microphoneURL.path, contents: Data([1]))
        FileManager.default.createFile(atPath: systemURL.path, contents: Data([2]))

        let sourceAlignment = MeetingSourceAlignment(
            meetingOriginHostTime: nil,
            microphone: .init(
                firstHostTime: nil,
                lastHostTime: nil,
                startOffsetMs: 0,
                writtenFrameCount: 24_000,
                sampleRate: 48_000
            ),
            system: .init(
                firstHostTime: nil,
                lastHostTime: nil,
                startOffsetMs: 150,
                writtenFrameCount: 24_000,
                sampleRate: 48_000
            )
        )

        if let speechEngine {
            let metadata = MeetingRecordingMetadata(
                sourceAlignment: sourceAlignment,
                speechEngine: speechEngine
            )
            try MeetingRecordingMetadataStore.save(metadata, folderURL: folderURL)
        } else {
            let legacyMetadata = try JSONEncoder().encode(["sourceAlignment": sourceAlignment])
            try legacyMetadata.write(
                to: folderURL.appendingPathComponent(MeetingRecordingMetadata.fileName),
                options: .atomic
            )
        }

        return (folderURL: folderURL, mixedURL: mixedURL)
    }
}

private struct MaterializeCall: Sendable {
    let transcription: Transcription
    let promptResults: [PromptResult]
}

private actor RecordingMeetingArtifactStore: MeetingArtifactStoring {
    private let materializeDelay: Duration?
    private let beforeMaterialize: (@Sendable (Int) async -> Void)?
    private let shouldFail: Bool
    private let materializeCallCountSignal = StateSignal<Int>()
    private var calls: [MaterializeCall] = []
    private var activeMaterializeCount = 0
    private(set) var startedMaterializeCount = 0
    private(set) var maxConcurrentMaterializeCount = 0

    init(
        materializeDelay: Duration? = nil,
        shouldFail: Bool = false,
        beforeMaterialize: (@Sendable (Int) async -> Void)? = nil
    ) {
        self.materializeDelay = materializeDelay
        self.beforeMaterialize = beforeMaterialize
        self.shouldFail = shouldFail
    }

    var materializeCalls: [MaterializeCall] {
        calls
    }

    var materializeCallCount: Int {
        calls.count
    }

    func waitForMaterializeCallCount(_ count: Int, timeout: Duration = .seconds(1)) async -> Bool {
        if calls.count >= count {
            return true
        }
        return await materializeCallCountSignal.wait(for: count, timeout: timeout)
    }

    func materialize(
        transcription: Transcription,
        promptResults: [PromptResult]
    ) async throws -> MeetingArtifactSnapshot {
        startedMaterializeCount += 1
        activeMaterializeCount += 1
        maxConcurrentMaterializeCount = max(maxConcurrentMaterializeCount, activeMaterializeCount)
        await beforeMaterialize?(startedMaterializeCount)
        if let materializeDelay {
            try? await Task.sleep(for: materializeDelay)
        }
        activeMaterializeCount -= 1
        if shouldFail {
            throw RecordingMeetingArtifactStoreError.materializationFailed
        }
        calls.append(MaterializeCall(transcription: transcription, promptResults: promptResults))
        await materializeCallCountSignal.emit(calls.count)

        let folderPath =
            MeetingArtifactStore.sessionFolderURL(for: transcription)?
            .standardizedFileURL.path
            ?? FileManager.default.temporaryDirectory.path
        return MeetingArtifactSnapshot(
            generatedAt: Date(),
            meetingID: transcription.id,
            title: transcription.fileName,
            folderPath: folderPath,
            manifestPath: "\(folderPath)/\(MeetingArtifactStore.manifestFileName)",
            markdownPath: "\(folderPath)/\(MeetingArtifactStore.markdownFileName)",
            transcriptPath: "\(folderPath)/\(MeetingArtifactStore.transcriptFileName)",
            notesPath: nil,
            promptResultsPath: "\(folderPath)/\(MeetingArtifactStore.promptResultsFileName)",
            promptResultsDirectoryPath: "\(folderPath)/\(MeetingArtifactStore.promptResultsDirectoryName)",
            promptResultCount: promptResults.count,
            calendarEventSnapshot: transcription.calendarEventSnapshot
        )
    }
}

private enum RecordingMeetingArtifactStoreError: Error {
    case materializationFailed
}
