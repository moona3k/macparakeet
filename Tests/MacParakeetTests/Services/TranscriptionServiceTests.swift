import XCTest
@testable import MacParakeetCore
import os

private actor MockYouTubeDownloader: YouTubeDownloading {
    var downloadCallCount = 0
    var lastURL: String?
    private let result: YouTubeDownloader.DownloadResult
    private let progressUpdates: [Int]

    init(result: YouTubeDownloader.DownloadResult, progressUpdates: [Int] = []) {
        self.result = result
        self.progressUpdates = progressUpdates
    }

    func download(url: String, onProgress: (@Sendable (Int) -> Void)?) async throws -> YouTubeDownloader.DownloadResult {
        downloadCallCount += 1
        lastURL = url
        for pct in progressUpdates {
            onProgress?(pct)
        }
        return result
    }
}

private actor BlockingYouTubeDownloader: YouTubeDownloading {
    private let result: YouTubeDownloader.DownloadResult
    private let started = TestAsyncSignal()
    private let release = TestAsyncSignal()

    init(result: YouTubeDownloader.DownloadResult) {
        self.result = result
    }

    func download(
        url: String,
        onProgress: (@Sendable (Int) -> Void)?
    ) async throws -> YouTubeDownloader.DownloadResult {
        await started.signal()
        await release.wait()
        return result
    }

    func waitUntilStarted() async {
        await started.wait()
    }

    func resume() async {
        await release.signal()
    }
}

private actor TestAsyncSignal {
    private var continuation: CheckedContinuation<Void, Never>?
    private var didSignal = false

    func signal() {
        didSignal = true
        continuation?.resume()
        continuation = nil
    }

    func wait() async {
        if didSignal { return }
        await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }
}

/// Deliberately non-cooperative: models/providers can finish after cancellation.
/// A continuation gate (rather than a sleep or AsyncStream) ensures cancellation
/// cannot release inference before the test explicitly permits its result.
private struct GatedTranscriptionDiarizer: DiarizationServiceProtocol {
    let started: XCTestExpectation
    let release: TestAsyncSignal
    let fails: Bool

    func diarize(
        audioURL: URL,
        speakerConstraint: SpeakerDiarizationConstraint?
    ) async throws -> MacParakeetDiarizationResult {
        started.fulfill()
        await release.wait()
        if fails { throw LLMError.providerError("Late test backend error") }
        return MacParakeetDiarizationResult(
            segments: [SpeakerSegment(speakerId: "S1", startMs: 0, endMs: 10_000)],
            speakerCount: 1,
            speakers: [SpeakerInfo(id: "S1", label: "Speaker 1")]
        )
    }

    func prepareModels(onProgress: (@Sendable (String) -> Void)?) async throws {}
    func isReady() async -> Bool { true }
}

/// Only title generation is gated; unrelated protocol methods use the shared
/// test mock so this fixture does not introduce another provider implementation.
private struct GatedTranscriptionTitleService: LLMServiceProtocol {
    let started: XCTestExpectation
    let release: TestAsyncSignal
    let fails: Bool
    private let fallback = MockLLMService()

    func generatePromptResult(transcript: String, systemPrompt: String?) async throws -> String {
        started.fulfill()
        await release.wait()
        if fails { throw LLMError.providerError("Late test title error") }
        return "Product Roadmap Review"
    }

    func generatePromptResultDetailed(transcript: String, systemPrompt: String?) async throws -> LLMResult {
        try await fallback.generatePromptResultDetailed(transcript: transcript, systemPrompt: systemPrompt)
    }

    func chat(
        question: String, transcript: String, userNotes: String?, history: [ChatMessage],
        source: TelemetryChatSource, conversationID: UUID
    ) async throws -> String {
        try await fallback.chat(
            question: question, transcript: transcript, userNotes: userNotes,
            history: history, source: source, conversationID: conversationID
        )
    }

    func chatDetailed(
        question: String, transcript: String, userNotes: String?, history: [ChatMessage],
        source: TelemetryChatSource, conversationID: UUID
    ) async throws -> LLMResult {
        try await fallback.chatDetailed(
            question: question, transcript: transcript, userNotes: userNotes,
            history: history, source: source, conversationID: conversationID
        )
    }

    func transform(text: String, prompt: String) async throws -> String {
        try await fallback.transform(text: text, prompt: prompt)
    }

    func transformDetailed(text: String, prompt: String) async throws -> LLMResult {
        try await fallback.transformDetailed(text: text, prompt: prompt)
    }

    func formatTranscript(
        transcript: String, promptTemplate: String, source: TelemetryFormatterSource, defaultPromptUsed: Bool
    ) async throws -> String {
        try await fallback.formatTranscript(
            transcript: transcript, promptTemplate: promptTemplate, source: source, defaultPromptUsed: defaultPromptUsed
        )
    }

    func formatTranscriptDetailed(
        transcript: String, promptTemplate: String, source: TelemetryFormatterSource, defaultPromptUsed: Bool
    ) async throws -> LLMFormatterResult {
        try await fallback.formatTranscriptDetailed(
            transcript: transcript, promptTemplate: promptTemplate, source: source, defaultPromptUsed: defaultPromptUsed
        )
    }

    func generatePromptResultStream(transcript: String, systemPrompt: String?) -> AsyncThrowingStream<String, Error> {
        fallback.generatePromptResultStream(transcript: transcript, systemPrompt: systemPrompt)
    }

    func chatStream(
        question: String, transcript: String, userNotes: String?, history: [ChatMessage],
        source: TelemetryChatSource, conversationID: UUID
    ) -> AsyncThrowingStream<String, Error> {
        fallback.chatStream(
            question: question, transcript: transcript, userNotes: userNotes,
            history: history, source: source, conversationID: conversationID
        )
    }

    func transformStream(text: String, prompt: String) -> AsyncThrowingStream<String, Error> {
        fallback.transformStream(text: text, prompt: prompt)
    }
}

private final class DiarizationConstraintRecorder: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: [SpeakerDiarizationConstraint?]())

    func record(_ constraint: SpeakerDiarizationConstraint?) {
        lock.withLock { $0.append(constraint) }
    }

    var constraints: [SpeakerDiarizationConstraint?] {
        lock.withLock { $0 }
    }
}

private actor MeetingVoiceprintSpy: SpeakerVoiceprintServicing {
    struct Evaluation: Sendable {
        let transcriptionId: UUID
        let fingerprint: TranscriptFingerprint
        let clusters: [SpeakerClusterObservation]
        let persistedTranscription: Transcription?
    }

    enum Failure: Error {
        case evaluationFailed
        case unexpectedOperation
    }

    private let transcriptions: TranscriptionRepository
    private let throwOnEvaluate: Bool
    private(set) var evaluations: [Evaluation] = []

    init(transcriptions: TranscriptionRepository, throwOnEvaluate: Bool) {
        self.transcriptions = transcriptions
        self.throwOnEvaluate = throwOnEvaluate
    }

    func evaluate(
        transcriptionId: UUID,
        fingerprint: TranscriptFingerprint,
        clusters: [SpeakerClusterObservation]
    ) async throws -> [SpeakerVoiceprintSuggestion] {
        evaluations.append(Evaluation(
            transcriptionId: transcriptionId,
            fingerprint: fingerprint,
            clusters: clusters,
            persistedTranscription: try transcriptions.fetch(id: transcriptionId)
        ))
        if throwOnEvaluate { throw Failure.evaluationFailed }
        return []
    }

    func enrollmentCandidate(
        transcriptionId: UUID, speakerId: String, fingerprint: TranscriptFingerprint
    ) async throws -> SpeakerClusterObservation? {
        throw Failure.unexpectedOperation
    }

    func pruneExpiredCandidates() async throws {
        throw Failure.unexpectedOperation
    }

    func enroll(
        displayName: String, observation: SpeakerClusterObservation, transcriptionId: UUID,
        fingerprint: TranscriptFingerprint, allowMergeIntoExistingName: Bool
    ) async throws -> SpeakerProfileEnrollment {
        throw Failure.unexpectedOperation
    }

    func confirm(
        _ suggestion: SpeakerVoiceprintSuggestion,
        transcriptionId: UUID, fingerprint: TranscriptFingerprint
    ) async throws {
        throw Failure.unexpectedOperation
    }

    func pendingSuggestions(
        transcriptionId: UUID, fingerprint: TranscriptFingerprint
    ) async throws -> [SpeakerVoiceprintSuggestion] {
        throw Failure.unexpectedOperation
    }

    func confirmedVoiceHolders(
        transcriptionId _: UUID, fingerprint _: TranscriptFingerprint
    ) async throws -> [UUID: String] {
        throw Failure.unexpectedOperation
    }

    func recognitionVoices() async throws -> [EnrolledVoice] { [] }
    func validateAssignment(
        profileId _: UUID, toSpeakerId _: String, transcriptionId _: UUID,
        fingerprint _: TranscriptFingerprint
    ) async throws -> SpeakerManualAssignment { .unknownProfile }
    func enrollCandidate(
        displayName _: String, speakerId _: String, transcriptionId _: UUID,
        fingerprint _: TranscriptFingerprint, allowMergeIntoExistingName _: Bool
    ) async throws -> SpeakerProfileEnrollment { .candidateUnavailable }

    func enrolledVoices() async throws -> [EnrolledVoice] {
        throw Failure.unexpectedOperation
    }

    func samples(profileId _: UUID) async throws -> [SpeakerProfileExemplar] {
        throw Failure.unexpectedOperation
    }

    func renameProfile(id _: UUID, to _: String) async throws {
        throw Failure.unexpectedOperation
    }

    func deleteSample(id _: UUID, profileId _: UUID) async throws -> Bool {
        throw Failure.unexpectedOperation
    }

    func forgetVoice(profileId _: UUID) async throws {
        throw Failure.unexpectedOperation
    }

    func forgetAllVoices() async throws {
        throw Failure.unexpectedOperation
    }

    func dismiss(
        _ suggestion: SpeakerVoiceprintSuggestion, transcriptionId: UUID,
        fingerprint: TranscriptFingerprint
    ) async throws {
        throw Failure.unexpectedOperation
    }

    func assign(
        profileId: UUID, toSpeakerId speakerId: String, transcriptionId: UUID,
        fingerprint: TranscriptFingerprint
    ) async throws -> SpeakerManualAssignment {
        throw Failure.unexpectedOperation
    }
}

private final class TelemetrySpy: TelemetryServiceProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var events: [TelemetryEventSpec] = []

    func send(_ event: TelemetryEventSpec) {
        lock.lock()
        events.append(event)
        lock.unlock()
    }

    func sendAndFlush(_ event: TelemetryEventSpec) async -> Bool {
        send(event)
        return true
    }

    func flush() async {}

    func clearQueue() {
        lock.lock()
        events.removeAll()
        lock.unlock()
    }

    func flushForTermination() {}

    func snapshot() -> [TelemetryEventSpec] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }
}

private actor FailingYouTubeDownloader: YouTubeDownloading {
    private let error: Error

    init(error: Error) {
        self.error = error
    }

    func download(url: String, onProgress: (@Sendable (Int) -> Void)?) async throws -> YouTubeDownloader.DownloadResult {
        throw error
    }
}

private actor StubPodcastResolver: PodcastResolving {
    var lastURL: String?
    private let episode: ResolvedPodcastEpisode?
    private let error: Error?

    init(episode: ResolvedPodcastEpisode) {
        self.episode = episode
        self.error = nil
    }

    init(error: Error) {
        self.episode = nil
        self.error = error
    }

    func resolve(url: String) async throws -> ResolvedPodcastEpisode {
        lastURL = url
        if let error { throw error }
        return episode!
    }
}

private actor StubPodcastSearchResolver: PodcastSearchResolving {
    var lastQuery: String?
    private let episode: ResolvedPodcastEpisode?
    private let error: Error?

    init(episode: ResolvedPodcastEpisode) {
        self.episode = episode
        self.error = nil
    }

    init(error: Error) {
        self.episode = nil
        self.error = error
    }

    func resolve(query: String) async throws -> ResolvedPodcastEpisode {
        lastQuery = query
        if let error { throw error }
        return episode!
    }
}

private actor StubPodcastAudioFetcher: PodcastAudioFetching {
    var fetchCallCount = 0
    var lastAudioURL: String?
    private let fileURL: URL
    private let progressUpdates: [Int]

    init(fileURL: URL, progressUpdates: [Int] = []) {
        self.fileURL = fileURL
        self.progressUpdates = progressUpdates
    }

    func fetch(
        audioURL: String,
        suggestedName: String?,
        onProgress: (@Sendable (Int) -> Void)?
    ) async throws -> URL {
        fetchCallCount += 1
        lastAudioURL = audioURL
        for pct in progressUpdates { onProgress?(pct) }
        return fileURL
    }
}

private final class SaveFailingTranscriptionRepository: TranscriptionRepositoryProtocol, @unchecked Sendable {
    private let error: Error

    init(error: Error) {
        self.error = error
    }

    func savePreservingUserMetadata(
        _ transcription: Transcription, originalFileName: String
    ) throws -> Transcription { throw error }

    func save(_ transcription: Transcription) throws {
        throw error
    }

    func fetch(id: UUID) throws -> Transcription? { nil }
    func fetchAll(limit: Int?) throws -> [Transcription] { [] }
    func delete(id: UUID) throws -> Bool { false }
    func deleteAll() throws {}
    func updateStatus(id: UUID, status: Transcription.TranscriptionStatus, errorMessage: String?) throws {}
}

private final class CapturingPlaybackConverter: YouTubeAudioPlaybackConverting, @unchecked Sendable {
    private let transformedPath: String
    private let expectation: XCTestExpectation
    private let capturedMetadata = OSAllocatedUnfairLock<YouTubeAudioArtifactMetadata?>(initialState: nil)

    init(transformedPath: String, expectation: XCTestExpectation) {
        self.transformedPath = transformedPath
        self.expectation = expectation
    }

    func convertToPlayableM4AIfNeeded(
        inputPath: String,
        metadata: YouTubeAudioArtifactMetadata?
    ) async throws -> String {
        capturedMetadata.withLock { $0 = metadata }
        expectation.fulfill()
        return transformedPath
    }

    func metadataSnapshot() -> YouTubeAudioArtifactMetadata? {
        capturedMetadata.withLock { $0 }
    }
}

private actor CapturingMeetingArtifactStore: MeetingArtifactStoring {
    private(set) var capturedTranscription: Transcription?
    private(set) var capturedPromptResults: [PromptResult] = []

    func materialize(
        transcription: Transcription,
        promptResults: [PromptResult]
    ) async throws -> MeetingArtifactSnapshot {
        capturedTranscription = transcription
        capturedPromptResults = promptResults

        let folderURL = MeetingArtifactStore.sessionFolderURL(for: transcription)
            ?? FileManager.default.temporaryDirectory
        return MeetingArtifactSnapshot(
            generatedAt: Date(),
            meetingID: transcription.id,
            title: transcription.fileName,
            folderPath: folderURL.path,
            manifestPath: folderURL.appendingPathComponent(MeetingArtifactStore.manifestFileName).path,
            markdownPath: folderURL.appendingPathComponent(MeetingArtifactStore.markdownFileName).path,
            transcriptPath: folderURL.appendingPathComponent(MeetingArtifactStore.transcriptFileName).path,
            notesPath: nil,
            promptResultsPath: folderURL.appendingPathComponent(MeetingArtifactStore.promptResultsFileName).path,
            promptResultsDirectoryPath: folderURL.appendingPathComponent(
                MeetingArtifactStore.promptResultsDirectoryName,
                isDirectory: true
            ).path,
            promptResultCount: promptResults.count
        )
    }
}

private struct StubMediaMetadataExtractor: MediaMetadataExtracting {
    let metadata: MediaMetadata

    func metadata(for fileURL: URL) async -> MediaMetadata {
        metadata
    }
}

private actor NonRoutedSTTTranscriber: STTTranscribing {
    func transcribe(
        audioPath: String,
        job: STTJobKind,
        onProgress: (@Sendable (Int, Int) -> Void)?
    ) async throws -> STTResult {
        STTResult(text: "default engine")
    }
}

private struct FailingEntitlements: EntitlementsChecking {
    let error: Error
    let state: EntitlementsState?

    init(error: Error, state: EntitlementsState? = nil) {
        self.error = error
        self.state = state
    }

    func assertCanTranscribe(now: Date) async throws {
        throw error
    }

    func currentState(now: Date) async -> EntitlementsState {
        state ?? Self.state(for: error, now: now)
    }

    private static func state(for error: Error, now: Date) -> EntitlementsState {
        switch error {
        case EntitlementsError.trialExpired:
            return EntitlementsState(access: .trialExpired(endedAt: now), licenseKeyMasked: nil, lastValidatedAt: nil)
        default:
            return EntitlementsState(access: .trialExpired(endedAt: now), licenseKeyMasked: nil, lastValidatedAt: nil)
        }
    }
}

private struct MeetingPreflightPlaybackConverter: AudioFileConverting {
    func convert(fileURL: URL) async throws -> URL { fileURL }

    func mixToM4A(
        inputURLs: [URL],
        outputURL: URL,
        sourceAlignment: MeetingSourceAlignment?
    ) async throws {
        // Both fixture tracks have the same timeline; copying one provides
        // decodable playback without requiring an external FFmpeg process.
        let sourceURL = try XCTUnwrap(inputURLs.first)
        try FileManager.default.copyItem(at: sourceURL, to: outputURL)
    }
}

private enum SegmentReplacementTestError: Error {
    case replacementFailed
}

private final class FailingReplaceSegmentRepository: SegmentRepositoryProtocol, @unchecked Sendable {
    private let delegate: SegmentRepository

    init(delegate: SegmentRepository) {
        self.delegate = delegate
    }

    func deleteSegments(transcriptionId: UUID) throws {
        try delegate.deleteSegments(transcriptionId: transcriptionId)
    }

    func replaceSegments(for transcription: Transcription) throws {
        throw SegmentReplacementTestError.replacementFailed
    }

    func fetch(transcriptionId: UUID) throws -> [Segment] {
        try delegate.fetch(transcriptionId: transcriptionId)
    }
}

final class TranscriptionServiceTests: XCTestCase {
    var dbManager: DatabaseManager!
    var service: TranscriptionService!
    var mockAudio: MockAudioProcessor!
    var mockSTT: MockSTTClient!
    var transcriptionRepo: TranscriptionRepository!
    var segmentRepo: SegmentRepository!
    var cardRepo: CardRepository!
    var promptResultRepo: PromptResultRepository!
    var llmRunRepo: LLMRunRepository!

    private func isConverting(_ progress: TranscriptionProgress) -> Bool {
        if case .converting = progress { return true }
        return false
    }

    private func isPreparingSpeechModel(_ progress: TranscriptionProgress) -> Bool {
        if case .preparingSpeechModel = progress { return true }
        return false
    }

    private func isTranscribing(_ progress: TranscriptionProgress, percent: Int) -> Bool {
        if case .transcribing(let actual) = progress { return actual == percent }
        return false
    }

    override func setUp() async throws {
        dbManager = try DatabaseManager()
        mockAudio = MockAudioProcessor()
        mockSTT = MockSTTClient()
        transcriptionRepo = TranscriptionRepository(dbQueue: dbManager.dbQueue)
        segmentRepo = SegmentRepository(dbQueue: dbManager.dbQueue)
        cardRepo = CardRepository(dbQueue: dbManager.dbQueue)
        promptResultRepo = PromptResultRepository(dbQueue: dbManager.dbQueue)
        llmRunRepo = LLMRunRepository(dbQueue: dbManager.dbQueue)
        Telemetry.configure(NoOpTelemetryService())

        service = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            segmentRepo: segmentRepo,
            knowledgeLayerMutator: KnowledgeLayerMutationService(dbQueue: dbManager.dbQueue)
        )
    }

    func testTranscribeFileSucceeds() async throws {
        let expectedResult = STTResult(
            text: "This is a transcription",
            words: [
                TimestampedWord(word: "This", startMs: 0, endMs: 200, confidence: 0.99),
                TimestampedWord(word: "is", startMs: 210, endMs: 350, confidence: 0.98),
                TimestampedWord(word: "a", startMs: 360, endMs: 400, confidence: 0.97),
                TimestampedWord(word: "transcription", startMs: 410, endMs: 1000, confidence: 0.96),
            ]
        )
        await mockSTT.configure(result: expectedResult)

        let fileURL = URL(fileURLWithPath: "/tmp/test.mp3")
        let result = try await service.transcribe(fileURL: fileURL)

        XCTAssertEqual(result.fileName, "test.mp3")
        XCTAssertEqual(result.rawTranscript, "This is a transcription")
        XCTAssertEqual(result.status, .completed)
        XCTAssertEqual(result.wordTimestamps?.count, 4)
        XCTAssertEqual(result.durationMs, 1000)

        // Verify saved to DB
        let fetched = try transcriptionRepo.fetch(id: result.id)
        XCTAssertNotNil(fetched)
        XCTAssertEqual(fetched?.status, .completed)
        XCTAssertEqual(fetched?.transcriptSegments?.map(\.text), ["This is a transcription"])
        let indexedText: [String] = try segmentRepo.fetch(transcriptionId: result.id).map(\.text)
        XCTAssertEqual(indexedText, ["This is a transcription"])
    }

    func testTranscribeFileMapsAndPersistsExplicitAudioTrackOrdinal() async throws {
        await mockSTT.configure(result: STTResult(text: "English dialogue"))
        let fileURL = URL(fileURLWithPath: "/tmp/episode.mkv")

        let result = try await service.transcribe(
            fileURL: fileURL,
            source: .file,
            audioTrackOrdinal: 1,
            onProgress: nil
        )

        let convertedAudioTrackOrdinal = await mockAudio.lastAudioTrackOrdinal
        XCTAssertEqual(convertedAudioTrackOrdinal, 1)
        XCTAssertEqual(result.audioTrackOrdinal, 1)
        XCTAssertEqual(try transcriptionRepo.fetch(id: result.id)?.audioTrackOrdinal, 1)
    }

    func testTranscribeFileReportsModelPreparationBeforeEngineProgress() async throws {
        await mockSTT.configure(result: STTResult(text: "Prepared transcription"))
        await mockSTT.configureTranscribeProgress([(current: 0, total: 10), (current: 1, total: 10)])
        let phasesLock = OSAllocatedUnfairLock(initialState: [TranscriptionProgress]())

        _ = try await service.transcribe(fileURL: URL(fileURLWithPath: "/tmp/preparation.wav")) { progress in
            phasesLock.withLock { $0.append(progress) }
        }

        let phases = phasesLock.withLock { $0 }
        XCTAssertGreaterThanOrEqual(phases.count, 4)
        guard phases.count >= 4 else { return }
        XCTAssertTrue(isConverting(phases[0]))
        XCTAssertTrue(isPreparingSpeechModel(phases[1]))
        XCTAssertTrue(isTranscribing(phases[2], percent: 0))
        XCTAssertTrue(isTranscribing(phases[3], percent: 10))
    }

    func testTranscribeFileUsesDedicatedTranscriptionEngineRoute() async throws {
        let selection = SpeechEngineSelection(engine: .cohere, language: "fr")
        service = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            segmentRepo: segmentRepo,
            fileSpeechEngineSelection: { selection }
        )
        await mockSTT.configure(result: STTResult(text: "bonjour", words: [], engine: .cohere))

        _ = try await service.transcribe(fileURL: URL(fileURLWithPath: "/tmp/meeting.m4a"))

        let selections = await mockSTT.speechEngineSelections
        XCTAssertEqual(selections, [selection])
    }

    func testTranscribeURLSnapshotsEngineBeforeDownload() async throws {
        let defaultsSuite = makeIsolatedDefaultsSuite("test.transcription-route.")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuite))
        SpeechEnginePreference.cohere.saveForTranscriptions(to: defaults)

        let downloadedAudio = try makeTempDownloadedAudio()
        let downloader = BlockingYouTubeDownloader(
            result: YouTubeDownloader.DownloadResult(
                audioFileURL: downloadedAudio,
                title: "Route snapshot",
                durationSeconds: 1,
                channelName: nil,
                thumbnailURL: nil,
                videoDescription: nil
            )
        )
        service = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            fileSpeechEngineSelection: { SpeechEngineSelection.transcription(defaults: defaults) },
            youtubeDownloader: downloader
        )
        await mockSTT.configure(result: STTResult(text: "snapshot", engine: .cohere))

        let task = Task {
            try await service.transcribeURL(urlString: "https://youtu.be/route-snapshot")
        }
        await downloader.waitUntilStarted()
        SpeechEnginePreference.parakeet.saveForTranscriptions(to: defaults)
        await downloader.resume()
        _ = try await task.value

        let selections = await mockSTT.speechEngineSelections
        XCTAssertEqual(selections.map(\.engine), [.cohere])
    }

    func testTranscribeFilePersistsDetectedLanguage() async throws {
        let telemetry = TelemetrySpy()
        Telemetry.configure(telemetry)
        defer { Telemetry.configure(NoOpTelemetryService()) }

        await mockSTT.configure(result: STTResult(text: "hello world", language: "KO-kr"))

        let result = try await service.transcribe(fileURL: URL(fileURLWithPath: "/tmp/korean.mp3"))

        XCTAssertEqual(result.language, "ko")
        XCTAssertEqual(try transcriptionRepo.fetch(id: result.id)?.language, "ko")

        let completed = try XCTUnwrap(telemetry.snapshot().reversed().first {
            if case .transcriptionCompleted = $0 { return true }
            return false
        })
        let props = try telemetryProps(for: completed)
        XCTAssertEqual(props["language"], "ko")
    }

    func testTranscribeFilePersistsEngineAttributionFromSTTResult() async throws {
        let telemetry = TelemetrySpy()
        Telemetry.configure(telemetry)
        defer { Telemetry.configure(NoOpTelemetryService()) }

        await mockSTT.configure(result: STTResult(
            text: "hello world",
            engine: .whisper,
            engineVariant: SpeechEnginePreference.defaultWhisperModelVariant
        ))

        let result = try await service.transcribe(fileURL: URL(fileURLWithPath: "/tmp/whisper.mp3"))

        XCTAssertEqual(result.engine, "whisper")
        XCTAssertEqual(result.engineVariant, SpeechEnginePreference.defaultWhisperModelVariant)
        let fetched = try transcriptionRepo.fetch(id: result.id)
        XCTAssertEqual(fetched?.engine, "whisper")
        XCTAssertEqual(fetched?.engineVariant, SpeechEnginePreference.defaultWhisperModelVariant)

        let operation = telemetry.snapshot().reversed().first {
            if case .transcriptionOperation = $0 { return true }
            return false
        }
        let operationEvent = try XCTUnwrap(operation)
        let props = try XCTUnwrap(operationEvent.props)
        XCTAssertEqual(props["speech_engine"], "whisper")
        XCTAssertEqual(props["engine_variant"], SpeechEnginePreference.defaultWhisperModelVariant)
    }

    func testTranscribeFileSkipsDiarizationWhenSTTProvidesNoWordTimings() async throws {
        let telemetry = TelemetrySpy()
        Telemetry.configure(telemetry)
        defer { Telemetry.configure(NoOpTelemetryService()) }

        await mockSTT.configure(result: STTResult(text: "cohere final", words: [], engine: .cohere))
        let diarization = MockDiarizationService()
        await diarization.configure(result: MacParakeetDiarizationResult(
            segments: [
                SpeakerSegment(speakerId: "S1", startMs: 0, endMs: 500),
                SpeakerSegment(speakerId: "S2", startMs: 500, endMs: 1_000),
            ],
            speakerCount: 2,
            speakers: [
                SpeakerInfo(id: "S1", label: "Speaker 1"),
                SpeakerInfo(id: "S2", label: "Speaker 2"),
            ]
        ))

        let service = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            shouldDiarize: { true },
            diarizationService: diarization
        )

        let result = try await service.transcribe(fileURL: URL(fileURLWithPath: "/tmp/cohere.mp3"))

        let diarizeCalled = await diarization.diarizeCalled
        XCTAssertFalse(diarizeCalled)
        XCTAssertEqual(result.rawTranscript, "cohere final")
        XCTAssertEqual(result.engine, "cohere")
        XCTAssertEqual(result.wordTimestamps?.isEmpty, true)
        XCTAssertNil(result.speakerCount)
        XCTAssertNil(result.speakers)
        XCTAssertNil(result.diarizationSegments)

        let fetched = try XCTUnwrap(transcriptionRepo.fetch(id: result.id))
        XCTAssertNil(fetched.speakerCount)
        XCTAssertNil(fetched.speakers)
        XCTAssertNil(fetched.diarizationSegments)

        let completed = try XCTUnwrap(telemetry.snapshot().reversed().first {
            if case .transcriptionCompleted = $0 { return true }
            return false
        })
        guard case .transcriptionCompleted(
            _,
            _,
            _,
            _,
            let speakerCount,
            let diarizationRequested,
            let diarizationApplied,
            _,
            _,
            _
        ) = completed else {
            return XCTFail("Expected transcription_completed telemetry")
        }
        XCTAssertNil(speakerCount)
        XCTAssertTrue(diarizationRequested)
        XCTAssertFalse(diarizationApplied)
    }

    func testTranscribeTransientFileDoesNotPersistCompletedRow() async throws {
        await mockSTT.configure(result: STTResult(text: "private transcript"))

        let result = try await service.transcribeTransient(fileURL: URL(fileURLWithPath: "/tmp/private.mp3"))

        XCTAssertEqual(result.rawTranscript, "private transcript")
        XCTAssertEqual(result.status, .completed)
        XCTAssertNil(try transcriptionRepo.fetch(id: result.id))
        XCTAssertTrue(try transcriptionRepo.fetchAll(limit: nil).isEmpty)
    }

    func testTranscribeTransientFileDoesNotPersistLLMRun() async throws {
        await mockSTT.configure(result: STTResult(text: "private transcript"))
        let mockLLMService = MockLLMService()
        mockLLMService.formatTranscriptResult = "Private transcript."

        let service = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            llmService: mockLLMService,
            llmRunRepo: llmRunRepo,
            shouldUseAIFormatter: { true },
            aiFormatterPromptTemplate: { AIFormatter.defaultPromptTemplate }
        )

        _ = try await service.transcribeTransient(fileURL: URL(fileURLWithPath: "/tmp/private.mp3"))

        XCTAssertEqual(mockLLMService.formatTranscriptCallCount, 1)
        XCTAssertEqual(try llmRunRepo.count(), 0)
    }

    func testTranscribeTransientFileDoesNotPersistFailureRow() async throws {
        await mockSTT.configure(error: STTError.transcriptionFailed("Model error"))

        do {
            _ = try await service.transcribeTransient(fileURL: URL(fileURLWithPath: "/tmp/private.mp3"))
            XCTFail("Expected transient transcription to throw")
        } catch let error as STTError {
            guard case .transcriptionFailed = error else {
                return XCTFail("Unexpected STT error: \(error)")
            }
        }

        XCTAssertTrue(try transcriptionRepo.fetchAll(limit: nil).isEmpty)
    }

    func testTranscribeFileDurationUsesMaximumWordEnd() async throws {
        await mockSTT.configure(result: STTResult(
            text: "out of order",
            words: [
                TimestampedWord(word: "later", startMs: 3000, endMs: 5000, confidence: 0.9),
                TimestampedWord(word: "earlier", startMs: 1000, endMs: 1500, confidence: 0.9),
            ]
        ))

        let result = try await service.transcribe(fileURL: URL(fileURLWithPath: "/tmp/out-of-order.mp3"))

        XCTAssertEqual(result.durationMs, 5000)
        XCTAssertEqual(try transcriptionRepo.fetch(id: result.id)?.durationMs, 5000)
    }

    func testTranscribeDragDropPreservesOriginalFilenameAndEmbeddedMediaMetadata() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("transcription-metadata-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("downloaded.m4a")
        try Data("audio".utf8).write(to: fileURL)

        let artwork = Data([0xFF, 0xD8, 0xFF, 0xD9])
        let thumbnailCache = ThumbnailCacheService(cacheDir: tempDir.appendingPathComponent("thumbs").path)
        let service = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            mediaMetadataExtractor: StubMediaMetadataExtractor(metadata: MediaMetadata(
                title: "Episode Title",
                author: "Show Host",
                description: "Episode notes",
                artworkData: artwork,
                durationMs: 12_000
            )),
            thumbnailCache: thumbnailCache
        )
        await mockSTT.configure(result: STTResult(
            text: "short transcript",
            words: [
                TimestampedWord(word: "short", startMs: 0, endMs: 900, confidence: 0.95),
            ]
        ))

        let result = try await service.transcribe(fileURL: fileURL, source: .dragDrop)
        let fetched = try XCTUnwrap(transcriptionRepo.fetch(id: result.id))
        let cachedThumbnail = try XCTUnwrap(thumbnailCache.cachedThumbnail(for: result.id))

        XCTAssertEqual(result.fileName, "downloaded.m4a")
        XCTAssertEqual(result.channelName, "Show Host")
        XCTAssertEqual(result.videoDescription, "Episode notes")
        XCTAssertEqual(result.durationMs, 12_000)
        XCTAssertEqual(fetched.fileName, "downloaded.m4a")
        XCTAssertEqual(fetched.channelName, "Show Host")
        XCTAssertEqual(fetched.videoDescription, "Episode notes")
        XCTAssertEqual(fetched.durationMs, 12_000)
        XCTAssertEqual(try Data(contentsOf: cachedThumbnail), artwork)
    }

    func testTranscribeURLBackfillsMissingMetadataFromDownloadedAudio() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("url-transcription-metadata-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let downloadedURL = try makeTempDownloadedAudio()
        defer { try? FileManager.default.removeItem(at: downloadedURL) }

        let downloader = MockYouTubeDownloader(result: YouTubeDownloader.DownloadResult(
            audioFileURL: downloadedURL,
            title: "",
            durationSeconds: nil
        ))
        let thumbnailCache = ThumbnailCacheService(cacheDir: tempDir.appendingPathComponent("thumbs").path)
        let service = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            youtubeDownloader: downloader,
            mediaMetadataExtractor: StubMediaMetadataExtractor(metadata: MediaMetadata(
                title: "Embedded Video Title",
                author: "Embedded Channel",
                description: "Embedded description",
                artworkData: Data([0xFF, 0xD8, 0xFF, 0xD9]),
                durationMs: 42_000
            )),
            thumbnailCache: thumbnailCache
        )
        await mockSTT.configure(result: STTResult(text: "Downloaded transcript"))

        let result = try await service.transcribeURL(urlString: "https://youtu.be/dQw4w9WgXcQ")
        let fetched = try XCTUnwrap(transcriptionRepo.fetch(id: result.id))

        XCTAssertEqual(result.fileName, "Embedded Video Title")
        XCTAssertEqual(result.channelName, "Embedded Channel")
        XCTAssertEqual(result.videoDescription, "Embedded description")
        XCTAssertEqual(result.durationMs, 42_000)
        XCTAssertEqual(fetched.fileName, "Embedded Video Title")
        XCTAssertEqual(fetched.channelName, "Embedded Channel")
        XCTAssertEqual(fetched.videoDescription, "Embedded description")
        XCTAssertEqual(fetched.durationMs, 42_000)
        XCTAssertNotNil(thumbnailCache.cachedThumbnail(for: result.id))
    }

    func testTranscribeURLTreatsNonPositiveDownloadDurationAsMissing() async throws {
        let downloadedURL = try makeTempDownloadedAudio()
        defer { try? FileManager.default.removeItem(at: downloadedURL) }

        let downloader = MockYouTubeDownloader(result: YouTubeDownloader.DownloadResult(
            audioFileURL: downloadedURL,
            title: "Downloaded Title",
            durationSeconds: 0
        ))
        let service = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            youtubeDownloader: downloader,
            mediaMetadataExtractor: StubMediaMetadataExtractor(metadata: MediaMetadata(durationMs: 42_000))
        )
        await mockSTT.configure(result: STTResult(text: "Downloaded transcript"))

        let result = try await service.transcribeURL(urlString: "https://youtu.be/dQw4w9WgXcQ")
        let fetched = try XCTUnwrap(transcriptionRepo.fetch(id: result.id))

        XCTAssertEqual(result.durationMs, 42_000)
        XCTAssertEqual(fetched.durationMs, 42_000)
    }

    func testTranscribeFileError() async throws {
        await mockSTT.configure(error: STTError.transcriptionFailed("Model error"))

        let fileURL = URL(fileURLWithPath: "/tmp/test.mp3")

        do {
            _ = try await service.transcribe(fileURL: fileURL)
            XCTFail("Should have thrown")
        } catch let error as STTError {
            if case .transcriptionFailed(let reason) = error {
                XCTAssertEqual(reason, "Model error")
            } else {
                XCTFail("Expected transcriptionFailed, got \(error)")
            }
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }

        // Verify error saved to DB
        let all = try transcriptionRepo.fetchAll(limit: nil)
        XCTAssertEqual(all.count, 1)
        XCTAssertEqual(all[0].status, .error)
    }

    func testTranscribeFileEntitlementFailureEmitsPreflightOperation() async throws {
        let telemetry = TelemetrySpy()
        Telemetry.configure(telemetry)
        defer { Telemetry.configure(NoOpTelemetryService()) }
        let service = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            entitlements: FailingEntitlements(error: EntitlementsError.trialExpired)
        )

        do {
            _ = try await service.transcribe(fileURL: URL(fileURLWithPath: "/tmp/test.mp3"))
            XCTFail("Should have thrown")
        } catch EntitlementsError.trialExpired {
            // Expected
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }

        let operation = telemetry.snapshot().reversed().first {
            if case .transcriptionOperation = $0 { return true }
            return false
        }
        let event = TelemetryEvent(
            spec: try XCTUnwrap(operation),
            appVer: "test",
            osVer: "test",
            locale: "en-US",
            chip: "test",
            session: "test"
        )
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let data = try encoder.encode(event)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let props = try XCTUnwrap(json["props"] as? [String: String])

        XCTAssertEqual(json["event"] as? String, "transcription_operation")
        XCTAssertEqual(props["outcome"], "unavailable")
        XCTAssertEqual(props["source"], "file")
        XCTAssertEqual(props["stage"], "preflight")
        XCTAssertEqual(props["error_type"], "EntitlementsError.trialExpired")
        XCTAssertNil(props["processing_seconds"])
    }

    func testTranscribeFileCancellationMarksRecordCancelled() async throws {
        await mockSTT.configure(error: CancellationError())

        let fileURL = URL(fileURLWithPath: "/tmp/test.mp3")

        do {
            _ = try await service.transcribe(fileURL: fileURL)
            XCTFail("Should have thrown")
        } catch is CancellationError {
            // Expected
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }

        let all = try transcriptionRepo.fetchAll(limit: nil)
        XCTAssertEqual(all.count, 1)
        XCTAssertEqual(all[0].status, .cancelled)
        XCTAssertNil(all[0].errorMessage)
    }

    func testTranscribeURLWithoutDownloaderThrows() async throws {
        // Service without youtubeDownloader should throw
        do {
            _ = try await service.transcribeURL(urlString: "https://youtu.be/dQw4w9WgXcQ")
            XCTFail("Should have thrown")
        } catch let error as YouTubeDownloadError {
            if case .ytDlpNotFound = error {
                // Expected — no YouTubeDownloader configured
            } else {
                XCTFail("Expected ytDlpNotFound, got \(error)")
            }
        }
    }

    func testConvertCalledBeforeSTT() async throws {
        let expectedResult = STTResult(text: "Hello")
        await mockSTT.configure(result: expectedResult)

        let fileURL = URL(fileURLWithPath: "/tmp/test.mp3")
        _ = try await service.transcribe(fileURL: fileURL)

        let convertCount = await mockAudio.convertCallCount
        XCTAssertEqual(convertCount, 1)

        let lastURL = await mockAudio.lastConvertURL
        XCTAssertEqual(lastURL?.path, "/tmp/test.mp3")
    }

    func testTranscribeAppliesAIFormatterAsFinalStep() async throws {
        await mockSTT.configure(result: STTResult(text: "hello world"))
        let mockLLMService = MockLLMService()
        mockLLMService.formatTranscriptResult = "Hello, world."
        mockLLMService.formatTranscriptProvider = "lmstudio"
        mockLLMService.formatTranscriptModel = "sotto-cleanup"
        mockLLMService.formatTranscriptUsage = LLMUsage(promptTokens: 10, completionTokens: 4, totalTokens: 14)
        mockLLMService.formatTranscriptStopReason = "stop"
        mockLLMService.formatTranscriptLatencyMs = 42

        let service = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            llmService: mockLLMService,
            llmRunRepo: llmRunRepo,
            shouldUseAIFormatter: { true },
            aiFormatterPromptTemplate: { AIFormatter.defaultPromptTemplate }
        )

        let result = try await service.transcribe(fileURL: URL(fileURLWithPath: "/tmp/test.mp3"))

        XCTAssertEqual(result.rawTranscript, "hello world")
        XCTAssertEqual(result.cleanTranscript, "Hello, world.")
        XCTAssertEqual(mockLLMService.formatTranscriptCallCount, 1)
        XCTAssertEqual(mockLLMService.lastFormattedTranscript, "hello world")

        let runs = try llmRunRepo.fetchForTranscription(id: result.id)
        XCTAssertEqual(runs.count, 1)
        XCTAssertEqual(runs.first?.feature, .formatterTranscription)
        XCTAssertEqual(runs.first?.status, .succeeded)
        XCTAssertEqual(runs.first?.provider, "lmstudio")
        XCTAssertEqual(runs.first?.model, "sotto-cleanup")
        XCTAssertEqual(runs.first?.promptTokens, 10)
        XCTAssertEqual(runs.first?.completionTokens, 4)
        XCTAssertEqual(runs.first?.totalTokens, 14)
        XCTAssertEqual(runs.first?.latencyMs, 42)
        XCTAssertEqual(runs.first?.inputChars, "hello world".count)
        XCTAssertEqual(runs.first?.outputChars, "Hello, world.".count)
        XCTAssertEqual(runs.first?.stopReason, "stop")
        XCTAssertEqual(runs.first?.defaultPromptUsed, true)
        XCTAssertEqual(runs.first?.messageCount, 2)
    }

    func testTranscribeFileStripsUmByDefaultInCleanMode() async throws {
        await mockSTT.configure(result: STTResult(text: "I um think we should ship it"))

        let cleanService = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            processingMode: { .clean }
        )

        let result = try await cleanService.transcribe(fileURL: URL(fileURLWithPath: "/tmp/test.mp3"))

        XCTAssertEqual(result.rawTranscript, "I um think we should ship it")
        XCTAssertEqual(result.cleanTranscript, "I think we should ship it")
    }

    func testTranscribeFilePreservesUmWhenFillerToggleIsOff() async throws {
        await mockSTT.configure(result: STTResult(text: "um, dois, três"))

        let cleanService = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            processingMode: { .clean },
            removeUmFiller: { false }
        )

        let result = try await cleanService.transcribe(fileURL: URL(fileURLWithPath: "/tmp/test.mp3"))

        XCTAssertEqual(result.rawTranscript, "um, dois, três")
        XCTAssertEqual(result.cleanTranscript, "Um, dois, três")
    }

    func testTranscribeFileKeepsSpokenPunctuationPhrasesAsWords() async throws {
        // Spoken punctuation is a dictation command. Recorded speech that
        // mentions a question mark must not become "a big? over his future".
        let transcript = "There's a big question mark over his future. The exclamation point is overused."
        await mockSTT.configure(result: STTResult(text: transcript))

        let cleanService = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            processingMode: { .clean }
        )

        let result = try await cleanService.transcribe(fileURL: URL(fileURLWithPath: "/tmp/test.mp3"))

        XCTAssertEqual(result.cleanTranscript, transcript)
    }

    func testTranscribeMeetingDoesNotStripFillersInCleanMode() async throws {
        let transcript = "Treffe dich um drei uh"
        await mockSTT.configure(result: STTResult(
            text: transcript,
            words: timestampedWords(from: transcript)
        ))
        let recording = try makeOneSourceMeetingRecording(displayName: "Um Meeting")
        defer { try? FileManager.default.removeItem(at: recording.folderURL) }

        let cleanService = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            segmentRepo: segmentRepo,
            knowledgeLayerMutator: KnowledgeLayerMutationService(dbQueue: dbManager.dbQueue),
            processingMode: { .clean },
            meetingArtifactStore: nil,
            meetingAutomationHookRunner: nil
        )

        let result = try await cleanService.transcribeMeeting(recording: recording)

        XCTAssertEqual(result.rawTranscript, transcript)
        XCTAssertNil(result.cleanTranscript)
    }

    func testTranscribeFormatsAICleanupWhenTranscriptExceedsOneSection() async throws {
        let seed = "hello world "
        let longTranscript = String(
            repeating: seed,
            count: (LLMService.formatterMaxSectionCharacters / seed.count) + 1
        )
        XCTAssertGreaterThan(longTranscript.count, LLMService.formatterMaxSectionCharacters)
        await mockSTT.configure(result: STTResult(text: longTranscript))
        let mockLLMService = MockLLMService()
        mockLLMService.formatTranscriptResult = "Cleaned long transcript."

        let service = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            processingMode: { .clean },
            llmService: mockLLMService,
            llmRunRepo: llmRunRepo,
            shouldUseAIFormatter: { true },
            aiFormatterPromptTemplate: { AIFormatter.defaultPromptTemplate }
        )

        let result = try await service.transcribe(fileURL: URL(fileURLWithPath: "/tmp/test.mp3"))

        XCTAssertEqual(result.rawTranscript, longTranscript)
        XCTAssertEqual(result.cleanTranscript, "Cleaned long transcript.")
        XCTAssertEqual(mockLLMService.formatTranscriptCallCount, 1)
        XCTAssertGreaterThan(
            mockLLMService.lastFormattedTranscript?.count ?? 0,
            LLMService.formatterMaxSectionCharacters
        )

        let runs = try llmRunRepo.fetchForTranscription(id: result.id)
        XCTAssertEqual(runs.count, 1)
        XCTAssertEqual(runs.first?.status, .succeeded)
    }

    func testTranscribeFallsBackWhenAIFormatterFailsAndPostsWarning() async throws {
        await mockSTT.configure(result: STTResult(text: "hello world"))
        let mockLLMService = MockLLMService()
        mockLLMService.errorToThrow = LLMError.formatterTruncated

        let warningPosted = expectation(description: "AI formatter warning posted")
        var warningMessage: String?
        let observer = NotificationCenter.default.addObserver(
            forName: .macParakeetAIFormatterWarning,
            object: nil,
            queue: nil
        ) { notification in
            guard let source = notification.userInfo?["source"] as? String, source == "transcription" else { return }
            warningMessage = notification.userInfo?["message"] as? String
            warningPosted.fulfill()
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let service = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            llmService: mockLLMService,
            llmRunRepo: llmRunRepo,
            shouldUseAIFormatter: { true },
            aiFormatterPromptTemplate: { AIFormatter.defaultPromptTemplate }
        )

        let result = try await service.transcribe(fileURL: URL(fileURLWithPath: "/tmp/test.mp3"))

        XCTAssertEqual(result.rawTranscript, "hello world")
        XCTAssertNil(result.cleanTranscript)
        XCTAssertEqual(mockLLMService.formatTranscriptCallCount, 1)
        await fulfillment(of: [warningPosted], timeout: 1.0)
        XCTAssertEqual(warningMessage, "AI formatter output was incomplete. Used standard cleanup.")

        let runs = try llmRunRepo.fetchForTranscription(id: result.id)
        XCTAssertEqual(runs.count, 1)
        XCTAssertEqual(runs.first?.feature, .formatterTranscription)
        XCTAssertEqual(runs.first?.status, .failed)
        XCTAssertEqual(runs.first?.inputChars, "hello world".count)
        XCTAssertEqual(runs.first?.outputChars, 0)
        XCTAssertNotNil(runs.first?.errorType)
    }

    func testTranscribePostsAuthenticationWarningWhenAIFormatterAuthFails() async throws {
        await mockSTT.configure(result: STTResult(text: "hello world"))
        let mockLLMService = MockLLMService()
        mockLLMService.errorToThrow = LLMError.authenticationFailed(nil)

        let warningPosted = expectation(description: "AI formatter auth warning posted")
        var warningMessage: String?
        let observer = NotificationCenter.default.addObserver(
            forName: .macParakeetAIFormatterWarning,
            object: nil,
            queue: nil
        ) { notification in
            guard let source = notification.userInfo?["source"] as? String, source == "transcription" else { return }
            warningMessage = notification.userInfo?["message"] as? String
            warningPosted.fulfill()
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let service = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            llmService: mockLLMService,
            shouldUseAIFormatter: { true },
            aiFormatterPromptTemplate: { AIFormatter.defaultPromptTemplate }
        )

        _ = try await service.transcribe(fileURL: URL(fileURLWithPath: "/tmp/test.mp3"))

        await fulfillment(of: [warningPosted], timeout: 1.0)
        XCTAssertEqual(warningMessage, "Authentication failed. Check your API key. Used standard cleanup.")
    }

    func testTranscribeURLKeepsDownloadedAudioByDefault() async throws {
        let downloadedURL = try makeTempDownloadedAudio()
        defer { try? FileManager.default.removeItem(at: downloadedURL) }

        let downloader = MockYouTubeDownloader(result: YouTubeDownloader.DownloadResult(
            audioFileURL: downloadedURL,
            title: "Video",
            durationSeconds: 120
        ))

        let expectedResult = STTResult(text: "Downloaded transcript")
        await mockSTT.configure(result: expectedResult)

        let service = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            youtubeDownloader: downloader
        )

        let result = try await service.transcribeURL(urlString: "https://youtu.be/dQw4w9WgXcQ")

        XCTAssertTrue(FileManager.default.fileExists(atPath: downloadedURL.path))
        XCTAssertEqual(result.filePath, downloadedURL.path)
    }

    func testTranscribeURLDeletesDownloadedAudioWhenDisabled() async throws {
        let downloadedURL = try makeTempDownloadedAudio()
        defer { try? FileManager.default.removeItem(at: downloadedURL) }

        let downloader = MockYouTubeDownloader(result: YouTubeDownloader.DownloadResult(
            audioFileURL: downloadedURL,
            title: "Video",
            durationSeconds: 120
        ))

        let expectedResult = STTResult(text: "Downloaded transcript")
        await mockSTT.configure(result: expectedResult)

        let service = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            shouldKeepDownloadedAudio: { false },
            youtubeDownloader: downloader
        )

        let result = try await service.transcribeURL(urlString: "https://youtu.be/dQw4w9WgXcQ")

        XCTAssertFalse(FileManager.default.fileExists(atPath: downloadedURL.path))
        XCTAssertNil(result.filePath)
    }

    func testTranscribeURLTransientDeletesDownloadedAudioAndDoesNotPersist() async throws {
        let downloadedURL = try makeTempDownloadedAudio()
        defer { try? FileManager.default.removeItem(at: downloadedURL) }

        let downloader = MockYouTubeDownloader(result: YouTubeDownloader.DownloadResult(
            audioFileURL: downloadedURL,
            title: "Video",
            durationSeconds: 120
        ))

        await mockSTT.configure(result: STTResult(text: "Downloaded transcript"))

        let service = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            shouldKeepDownloadedAudio: { true },
            youtubeDownloader: downloader
        )

        let result = try await service.transcribeURLTransient(urlString: "https://youtu.be/dQw4w9WgXcQ")

        XCTAssertEqual(result.rawTranscript, "Downloaded transcript")
        XCTAssertFalse(FileManager.default.fileExists(atPath: downloadedURL.path))
        XCTAssertNil(result.filePath)
        XCTAssertNil(try transcriptionRepo.fetch(id: result.id))
        XCTAssertTrue(try transcriptionRepo.fetchAll(limit: nil).isEmpty)
    }

    func testTranscribeURLDeletesDownloadedAudioWhenPersistenceFails() async throws {
        struct SaveError: Error {}

        let downloadedURL = try makeTempDownloadedAudio()
        defer { try? FileManager.default.removeItem(at: downloadedURL) }

        let downloader = MockYouTubeDownloader(result: YouTubeDownloader.DownloadResult(
            audioFileURL: downloadedURL,
            title: "Video",
            durationSeconds: 120
        ))

        let service = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: SaveFailingTranscriptionRepository(error: SaveError()),
            shouldKeepDownloadedAudio: { true },
            youtubeDownloader: downloader
        )

        do {
            _ = try await service.transcribeURL(urlString: "https://youtu.be/dQw4w9WgXcQ")
            XCTFail("Expected save failure")
        } catch is SaveError {
            XCTAssertFalse(FileManager.default.fileExists(atPath: downloadedURL.path))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testTranscribeURLForwardsDownloadProgressToPhaseCallback() async throws {
        let downloadedURL = try makeTempDownloadedAudio()
        defer { try? FileManager.default.removeItem(at: downloadedURL) }

        let downloader = MockYouTubeDownloader(
            result: YouTubeDownloader.DownloadResult(
                audioFileURL: downloadedURL,
                title: "Video",
                durationSeconds: 120
            ),
            progressUpdates: [7, 42, 100]
        )

        await mockSTT.configure(result: STTResult(text: "Downloaded transcript"))

        let service = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            youtubeDownloader: downloader
        )

        let phasesLock = OSAllocatedUnfairLock(initialState: [TranscriptionProgress]())
        _ = try await service.transcribeURL(urlString: "https://youtu.be/dQw4w9WgXcQ") { progress in
            phasesLock.withLock { $0.append(progress) }
        }
        let phases = phasesLock.withLock { $0 }

        XCTAssertTrue(phases.contains { if case .downloading(0) = $0 { true } else { false } })
        XCTAssertTrue(phases.contains { if case .downloading(7) = $0 { true } else { false } })
        XCTAssertTrue(phases.contains { if case .downloading(42) = $0 { true } else { false } })
        XCTAssertTrue(phases.contains { if case .downloading(100) = $0 { true } else { false } })
        XCTAssertTrue(phases.contains { if case .preparingSpeechModel = $0 { true } else { false } })
        XCTAssertFalse(
            phases.contains { if case .transcribing = $0 { true } else { false } },
            "TranscriptionService should not invent a 0% event before the engine reports measurable progress"
        )
    }

    func testTranscribeURLPassesYouTubeMetadataToPlaybackConversion() async throws {
        let downloadedURL = try makeTempDownloadedAudio(fileExtension: "webm")
        defer { try? FileManager.default.removeItem(at: downloadedURL) }

        let downloader = MockYouTubeDownloader(result: YouTubeDownloader.DownloadResult(
            audioFileURL: downloadedURL,
            title: "Video Title",
            durationSeconds: 120,
            channelName: "Channel Name",
            thumbnailURL: "https://img.example/thumb.jpg",
            videoDescription: "Video description"
        ))
        let conversionExpectation = expectation(description: "playback conversion received metadata")
        let converter = CapturingPlaybackConverter(
            transformedPath: downloadedURL.deletingPathExtension().appendingPathExtension("m4a").path,
            expectation: conversionExpectation
        )

        await mockSTT.configure(result: STTResult(text: "Downloaded transcript"))

        let service = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            youtubeDownloader: downloader,
            playbackConverter: converter
        )

        _ = try await service.transcribeURL(urlString: "https://youtu.be/dQw4w9WgXcQ")
        await fulfillment(of: [conversionExpectation], timeout: 2.0)

        let metadata = try XCTUnwrap(converter.metadataSnapshot())
        XCTAssertEqual(metadata.title, "Video Title")
        XCTAssertEqual(metadata.artist, "Channel Name")
        XCTAssertEqual(metadata.description, "Video description")
        XCTAssertEqual(metadata.thumbnailURL, "https://img.example/thumb.jpg")
    }

    func testTranscribeURLAcceptsGenericMediaURLThroughDownloader() async throws {
        let downloadedURL = try makeTempDownloadedAudio()
        defer { try? FileManager.default.removeItem(at: downloadedURL) }
        let facebookURL = "https://www.facebook.com/reel/1998924354042801"

        let downloader = MockYouTubeDownloader(result: YouTubeDownloader.DownloadResult(
            audioFileURL: downloadedURL,
            title: "Facebook Reel",
            durationSeconds: 85
        ))

        await mockSTT.configure(result: STTResult(text: "Downloaded transcript"))

        let service = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            shouldKeepDownloadedAudio: { false },
            youtubeDownloader: downloader
        )

        let result = try await service.transcribeURL(urlString: "  \(facebookURL)\n")
        let fetched = try XCTUnwrap(transcriptionRepo.fetch(id: result.id))
        let lastDownloadURL = await downloader.lastURL

        XCTAssertEqual(lastDownloadURL, facebookURL)
        XCTAssertEqual(result.sourceURL, facebookURL)
        XCTAssertEqual(result.fileName, "Facebook Reel")
        XCTAssertEqual(result.rawTranscript, "Downloaded transcript")
        XCTAssertEqual(fetched.sourceURL, facebookURL)
        XCTAssertEqual(fetched.sourceType, .youtube)
    }

    func testTranscribeURLResolvesApplePodcastsLinkAndFetchesNatively() async throws {
        let downloadedURL = try makeTempDownloadedAudio(fileExtension: "mp3")
        defer { try? FileManager.default.removeItem(at: downloadedURL) }
        let applePodcastsURL = "https://podcasts.apple.com/us/podcast/the-daily/id1200361736?i=1000654321987"
        let enclosureURL = "https://cdn.example.com/audio/42.mp3"

        let resolver = StubPodcastResolver(episode: ResolvedPodcastEpisode(
            audioURL: enclosureURL,
            episodeTitle: "Episode 42: On Patience",
            showName: "The Daily",
            artworkURL: "https://art.example.com/600.jpg",
            episodeDescription: "A long-form episode description.",
            durationSeconds: 1830,
            releaseDate: "2024-06-01"
        ))
        // Podcasts fetch the enclosure with the native downloader, not yt-dlp.
        let fetcher = StubPodcastAudioFetcher(fileURL: downloadedURL)

        await mockSTT.configure(result: STTResult(text: "Podcast transcript"))

        let service = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            shouldKeepDownloadedAudio: { false },
            podcastResolver: resolver,
            podcastAudioFetcher: fetcher
        )

        let result = try await service.transcribeURL(urlString: "  \(applePodcastsURL)\n")
        let fetched = try XCTUnwrap(transcriptionRepo.fetch(id: result.id))

        // The native fetcher receives the resolved enclosure, not the page URL.
        let lastResolveURL = await resolver.lastURL
        let lastFetchURL = await fetcher.lastAudioURL
        XCTAssertEqual(lastResolveURL, applePodcastsURL)
        XCTAssertEqual(lastFetchURL, enclosureURL)

        XCTAssertEqual(result.sourceType, .podcast)
        XCTAssertEqual(fetched.sourceType, .podcast)
        XCTAssertEqual(result.sourceURL, applePodcastsURL)
        XCTAssertEqual(result.fileName, "Episode 42: On Patience")
        XCTAssertEqual(result.channelName, "The Daily")
        XCTAssertEqual(result.thumbnailURL, "https://art.example.com/600.jpg")
        XCTAssertEqual(result.videoDescription, "A long-form episode description.")
        XCTAssertEqual(result.durationMs, 1_830_000)
        XCTAssertEqual(result.rawTranscript, "Podcast transcript")
    }

    func testTranscribePodcastQueryResolvesSearchAndPersistsPodcastSource() async throws {
        let downloadedURL = try makeTempDownloadedAudio(fileExtension: "mp3")
        defer { try? FileManager.default.removeItem(at: downloadedURL) }
        let enclosureURL = "https://cdn.example.com/705.mp3"

        let searchResolver = StubPodcastSearchResolver(episode: ResolvedPodcastEpisode(
            audioURL: enclosureURL,
            episodeTitle: "Episode 705: Train Your AI Team",
            showName: "Everyday AI",
            artworkURL: "https://art.example.com/eai.jpg",
            episodeDescription: "Training your team.",
            durationSeconds: 2700,
            releaseDate: "2024-07-01"
        ))
        let fetcher = StubPodcastAudioFetcher(fileURL: downloadedURL)
        await mockSTT.configure(result: STTResult(text: "Search transcript"))

        let service = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            shouldKeepDownloadedAudio: { false },
            podcastSearchResolver: searchResolver,
            podcastAudioFetcher: fetcher
        )

        let result = try await service.transcribePodcastQuery(query: "Everyday AI episode 705 train your team")
        let fetched = try XCTUnwrap(transcriptionRepo.fetch(id: result.id))

        let lastQuery = await searchResolver.lastQuery
        let lastFetchURL = await fetcher.lastAudioURL
        XCTAssertEqual(lastQuery, "Everyday AI episode 705 train your team")
        XCTAssertEqual(lastFetchURL, enclosureURL)

        XCTAssertEqual(result.sourceType, .podcast)
        XCTAssertEqual(fetched.sourceType, .podcast)
        XCTAssertEqual(result.fileName, "Episode 705: Train Your AI Team")
        XCTAssertEqual(result.channelName, "Everyday AI")
        XCTAssertEqual(result.durationMs, 2_700_000)
        XCTAssertEqual(result.rawTranscript, "Search transcript")
    }

    func testTranscribeURLEmitsPodcastSourceTelemetryOnResolveFailure() async throws {
        let telemetry = TelemetrySpy()
        Telemetry.configure(telemetry)
        defer { Telemetry.configure(NoOpTelemetryService()) }

        let fetcher = StubPodcastAudioFetcher(fileURL: URL(fileURLWithPath: "/tmp/unused.mp3"))
        let resolver = StubPodcastResolver(error: PodcastResolveError.episodeNotFound)

        let service = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            podcastResolver: resolver,
            podcastAudioFetcher: fetcher
        )

        do {
            _ = try await service.transcribeURL(urlString: "https://podcasts.apple.com/us/podcast/x/id1?i=2")
            XCTFail("Should have thrown")
        } catch let error as PodcastResolveError {
            XCTAssertEqual(error, .episodeNotFound)
        }

        let fetchCount = await fetcher.fetchCallCount
        XCTAssertEqual(fetchCount, 0, "Audio fetch must not run when resolution fails")

        let failedEvent = telemetry.snapshot().reversed().first {
            if case .transcriptionFailed = $0 { return true }
            return false
        }
        guard case .transcriptionFailed(let source, let stage, _, _) = try XCTUnwrap(failedEvent) else {
            return XCTFail("Expected transcription_failed telemetry")
        }
        XCTAssertEqual(source, .podcast)
        XCTAssertEqual(stage, .download)
    }

    func testTranscribeMeetingUsesFinalizeLaneAndMergesFreshSourceTranscriptsByAlignment() async throws {
        let telemetry = TelemetrySpy()
        Telemetry.configure(telemetry)
        defer { Telemetry.configure(NoOpTelemetryService()) }
        let recordingFolder = URL(fileURLWithPath: AppPaths.tempDir)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: recordingFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: recordingFolder) }

        let mixedURL = recordingFolder.appendingPathComponent("meeting-playback.m4a")
        let microphoneURL = recordingFolder.appendingPathComponent("microphone-raw.m4a")
        let systemURL = recordingFolder.appendingPathComponent("system-raw.m4a")
        XCTAssertTrue(FileManager.default.createFile(atPath: mixedURL.path, contents: Data("mixed".utf8)))
        XCTAssertTrue(FileManager.default.createFile(atPath: microphoneURL.path, contents: Data("microphone".utf8)))
        XCTAssertTrue(FileManager.default.createFile(atPath: systemURL.path, contents: Data("system".utf8)))

        await mockSTT.configureSequence(results: [
            STTResult(
                text: "Hello there",
                words: [
                    TimestampedWord(word: "Hello", startMs: 50, endMs: 260, confidence: 0.9),
                    TimestampedWord(word: "there", startMs: 300, endMs: 540, confidence: 0.9),
                ]
            ),
            STTResult(
                text: "Sounds good",
                words: [
                    TimestampedWord(word: "Sounds", startMs: 20, endMs: 280, confidence: 0.9),
                    TimestampedWord(word: "good", startMs: 320, endMs: 560, confidence: 0.9),
                ]
            ),
        ])

        let recording = MeetingRecordingOutput(
            sessionID: UUID(),
            displayName: "Meeting Demo",
            folderURL: recordingFolder,
            mixedAudioURL: mixedURL,
            microphoneAudioURL: microphoneURL,
            systemAudioURL: systemURL,
            durationSeconds: 1.5,
            sourceAlignment: MeetingSourceAlignment(
                meetingOriginHostTime: nil,
                microphone: .init(firstHostTime: nil, lastHostTime: nil, startOffsetMs: 0, writtenFrameCount: 24_000, sampleRate: 48_000),
                system: .init(firstHostTime: nil, lastHostTime: nil, startOffsetMs: 900, writtenFrameCount: 24_000, sampleRate: 48_000)
            )
        )

        let phasesLock = OSAllocatedUnfairLock(initialState: [TranscriptionProgress]())
        let result = try await service.transcribeMeeting(recording: recording) { progress in
            phasesLock.withLock { $0.append(progress) }
        }
        let sttCallCount = await mockSTT.transcribeCallCount
        let jobs = await mockSTT.jobs
        let convertCallCount = await mockAudio.convertCallCount
        let convertURLs = await mockAudio.convertURLs

        XCTAssertEqual(result.fileName, "Meeting Demo")
        XCTAssertEqual(result.filePath, mixedURL.path)
        XCTAssertEqual(result.rawTranscript, "Hello there Sounds good")
        XCTAssertEqual(result.speakerCount, 2)
        XCTAssertEqual(result.speakers, [
            SpeakerInfo(id: "microphone", label: "Me"),
            SpeakerInfo(id: "system", label: "Others"),
        ])
        XCTAssertEqual(result.diarizationSegments, [
            DiarizationSegmentRecord(speakerId: "microphone", startMs: 50, endMs: 540),
            DiarizationSegmentRecord(speakerId: "system", startMs: 920, endMs: 1460),
        ])
        XCTAssertEqual(result.wordTimestamps?.map(\.speakerId), ["microphone", "microphone", "system", "system"])
        XCTAssertEqual(result.wordTimestamps?.map(\.startMs), [50, 300, 920, 1220])
        let indexedText: [String] = try segmentRepo.fetch(transcriptionId: result.id).map(\.text)
        let durableText: [String]? = result.transcriptSegments?.map(\.text)
        XCTAssertEqual(indexedText, durableText)
        XCTAssertEqual(sttCallCount, 2)
        XCTAssertEqual(jobs, [.meetingFinalize, .meetingFinalize])
        XCTAssertEqual(convertCallCount, 2)
        XCTAssertEqual(convertURLs, [microphoneURL, systemURL])
        XCTAssertEqual(
            phasesLock.withLock { phases in
                phases.filter { if case .preparingSpeechModel = $0 { true } else { false } }.count
            },
            2,
            "Each separately scheduled meeting source should report indeterminate model preparation"
        )

        let events = telemetry.snapshot()
        let completedEvent = events.reversed().first {
            if case .transcriptionCompleted = $0 { return true }
            return false
        }
        guard case .transcriptionCompleted(
            let source,
            _,
            _,
            _,
            let speakerCount,
            let diarizationRequested,
            let diarizationApplied,
            _,
            _,
            _
        ) = try XCTUnwrap(completedEvent) else {
            return XCTFail("Expected transcription_completed telemetry")
        }
        XCTAssertEqual(source, .meeting)
        XCTAssertEqual(speakerCount, 2)
        XCTAssertFalse(diarizationRequested)
        XCTAssertFalse(diarizationApplied)
    }

    func testTranscribeMeetingUsesValidatedCleanedMicForMicrophoneSource() async throws {
        let recordingFolder = URL(fileURLWithPath: AppPaths.tempDir)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: recordingFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: recordingFolder) }

        let mixedURL = recordingFolder.appendingPathComponent("meeting-playback.m4a")
        let microphoneURL = recordingFolder.appendingPathComponent("microphone-raw.m4a")
        let systemURL = recordingFolder.appendingPathComponent("system-raw.m4a")
        let cleanedURL = recordingFolder.appendingPathComponent("microphone-cleaned.m4a")
        XCTAssertTrue(FileManager.default.createFile(atPath: mixedURL.path, contents: Data("mixed".utf8)))
        XCTAssertTrue(FileManager.default.createFile(atPath: microphoneURL.path, contents: Data("microphone".utf8)))
        XCTAssertTrue(FileManager.default.createFile(atPath: systemURL.path, contents: Data("system".utf8)))
        try await MeetingCleanedMicRenderer.encodeMonoFloat(
            [Float](repeating: 0.05, count: 1_600),
            sampleRate: 16_000,
            to: cleanedURL,
            fileManager: .default)

        await mockSTT.configureSequence(results: [
            STTResult(text: "local words", words: [
                TimestampedWord(word: "local", startMs: 0, endMs: 200, confidence: 0.9),
            ]),
            STTResult(text: "remote words", words: [
                TimestampedWord(word: "remote", startMs: 0, endMs: 200, confidence: 0.9),
            ]),
        ])

        let recording = MeetingRecordingOutput(
            sessionID: UUID(),
            displayName: "Cleaned Mic Meeting",
            folderURL: recordingFolder,
            mixedAudioURL: mixedURL,
            microphoneAudioURL: microphoneURL,
            systemAudioURL: systemURL,
            cleanedMicrophoneAudioURL: cleanedURL,
            durationSeconds: 1.0,
            sourceAlignment: MeetingSourceAlignment(
                meetingOriginHostTime: nil,
                microphone: .init(
                    firstHostTime: nil,
                    lastHostTime: nil,
                    startOffsetMs: 0,
                    writtenFrameCount: 16_000,
                    sampleRate: 16_000),
                system: .init(
                    firstHostTime: nil,
                    lastHostTime: nil,
                    startOffsetMs: 0,
                    writtenFrameCount: 16_000,
                    sampleRate: 16_000)
            )
        )

        _ = try await service.transcribeMeeting(recording: recording)

        let convertURLs = await mockAudio.convertURLs
        XCTAssertEqual(convertURLs, [cleanedURL, systemURL])
    }

    func testTranscribeMeetingWaitsForCleanedMicRenderAndUsesCleanedSource() async throws {
        let fixture = try makeDualSourceMeetingRecording(displayName: "Cleaned Mic Ready")
        defer { try? FileManager.default.removeItem(at: fixture.folderURL) }

        let cleanedURL = fixture.folderURL.appendingPathComponent("microphone-cleaned.m4a")
        let renderTask = Task<MeetingCleanedMicrophoneRenderCompletion, Never> {
            do {
                try await Task.sleep(for: .milliseconds(100))
                try await MeetingCleanedMicRenderer.encodeMonoFloat(
                    [Float](repeating: 0.05, count: 1_600),
                    sampleRate: 16_000,
                    to: cleanedURL,
                    fileManager: .default)
                return .rendered(cleanedURL)
            } catch {
                return .fallback(.rawRenderFailed)
            }
        }

        let recording = try makeDualSourceMeetingRecording(
            displayName: "Cleaned Mic Ready",
            folderURL: fixture.folderURL,
            cleanedURL: cleanedURL,
            readiness: .scheduled(outputURL: cleanedURL, task: renderTask)
        )
        await mockSTT.configureSequence(results: meetingSourceSTTResults())
        let service = makeTranscriptionService(cleanedMicTimeoutSeconds: 2)

        _ = try await service.transcribeMeeting(recording: recording)

        let convertURLs = await mockAudio.convertURLs
        XCTAssertEqual(convertURLs, [cleanedURL, recording.systemAudioURL])
        XCTAssertDiagnosticLogContains(
            sessionID: recording.sessionID,
            reason: .cleanedUsed
        )
    }

    func testPreparedCaptureEntitlementFailureDefersCleanedMicRendererUntilRetry() async throws {
        let folderURL = URL(fileURLWithPath: AppPaths.tempDir)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folderURL) }
        let microphoneURL = folderURL.appendingPathComponent("microphone-raw.m4a")
        let systemURL = folderURL.appendingPathComponent("system-raw.m4a")
        try await MeetingCleanedMicRenderer.encodeMonoFloat(
            [Float](repeating: 0.05, count: 16_000),
            sampleRate: 16_000,
            to: microphoneURL,
            fileManager: .default
        )
        try FileManager.default.copyItem(at: microphoneURL, to: systemURL)
        let track = MeetingSourceAlignment.Track(
            firstHostTime: nil, lastHostTime: nil, startOffsetMs: 0,
            writtenFrameCount: 16_000, sampleRate: 16_000
        )
        let sessionID = UUID()
        let renderStarts = OSAllocatedUnfairLock(initialState: 0)
        let capture = MeetingRecordingCapture(
            lock: MeetingRecordingLockFile(
                sessionId: sessionID, startedAt: Date(), displayName: "Preflight Retry",
                state: .awaitingTranscription
            ),
            metadata: MeetingRecordingMetadata(
                sourceAlignment: .init(meetingOriginHostTime: nil, microphone: track, system: track)
            ),
            folderURL: folderURL,
            microphoneAudioURL: microphoneURL,
            systemAudioURL: systemURL,
            cleanedMicrophonePreparation: MeetingRecordingCapture.makeCleanedMicrophonePreparation(
                folderURL: folderURL, microphoneURL: microphoneURL, systemURL: systemURL,
                sessionID: sessionID, conditionerFactory: { PassthroughMicConditioner() },
                scheduler: { outputURL, _, _, _, _, _, _, _ in
                    renderStarts.withLock { $0 += 1 }
                    let task = Task<MeetingCleanedMicrophoneRenderCompletion, Never> {
                        do {
                            try FileManager.default.copyItem(at: microphoneURL, to: outputURL)
                            return .rendered(outputURL)
                        } catch {
                            return .fallback(.rawRenderFailed)
                        }
                    }
                    return .scheduled(outputURL: outputURL, task: task)
                }
            )
        )
        let stub = capture.makeProcessingTranscription()
        try transcriptionRepo.save(stub)
        XCTAssertNil(try transcriptionRepo.fetch(id: stub.id)?.durationMs)

        // Exercise the production capture handoff: a synthetic deferred handle
        // would miss a renderer accidentally started during playback preparation.
        let recording = try await capture.preparePlayback(using: MeetingPreflightPlaybackConverter())
        XCTAssertTrue(MeetingRecordingOutput.isViablePlaybackFile(at: recording.mixedAudioURL))
        XCTAssertGreaterThan(recording.durationSeconds, 0)
        XCTAssertNotNil(recording.sourceAlignment.microphone)
        XCTAssertNotNil(recording.sourceAlignment.system)
        let cleanedURL = try XCTUnwrap(recording.cleanedMicrophoneAudioURL)
        let blockedService = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            entitlements: FailingEntitlements(error: EntitlementsError.trialExpired),
            meetingArtifactStore: nil,
            meetingAutomationHookRunner: nil
        )

        do {
            _ = try await blockedService.finalizeMeetingTranscription(recording: recording, updating: stub.id)
            XCTFail("Expected entitlement preflight to reject finalization")
        } catch EntitlementsError.trialExpired {}

        XCTAssertEqual(renderStarts.withLock { $0 }, 0, "Preflight failure must leave no cleaned-mic writer running")
        XCTAssertFalse(FileManager.default.fileExists(atPath: cleanedURL.path))
        let conversionCount = await mockAudio.convertCallCount
        let sttCount = await mockSTT.transcribeCallCount
        XCTAssertEqual(conversionCount, 0)
        XCTAssertEqual(sttCount, 0)
        let pending = try XCTUnwrap(transcriptionRepo.fetch(id: stub.id))
        XCTAssertNil(pending.durationMs)
        XCTAssertNil(pending.rawTranscript)

        let retryRecording = try await capture.preparePlayback(using: MeetingPreflightPlaybackConverter())
        XCTAssertEqual(renderStarts.withLock { $0 }, 0, "Retry preparation must also defer its writer")
        await mockSTT.configureSequence(results: meetingSourceSTTResults())
        let retryService = makeTranscriptionService(cleanedMicTimeoutSeconds: 5)
        let completed = try await retryService.finalizeMeetingTranscription(
            recording: retryRecording, updating: stub.id
        )

        XCTAssertEqual(completed.id, stub.id)
        XCTAssertEqual(completed.status, .completed)
        XCTAssertEqual(completed.durationMs, retryRecording.playableDurationMs)
        XCTAssertEqual(try transcriptionRepo.count(), 1)
        let conversionURLs = await mockAudio.convertURLs
        XCTAssertEqual(conversionURLs, [cleanedURL, systemURL])
        let repeatedDecision = try await retryRecording.resolvedMicrophoneTranscriptionSource(
            policy: .init(floorSeconds: 5, durationMultiplier: 0, capSeconds: 5)
        )
        XCTAssertEqual(repeatedDecision.reason, .cleanedUsed)
        XCTAssertEqual(renderStarts.withLock { $0 }, 1, "Successful consumption must start exactly one renderer")
    }

    func testTranscribeMeetingFallsBackToRawMicWhenCleanedMicDeadlineExpires() async throws {
        let recording = try makeDualSourceMeetingRecording(
            displayName: "Cleaned Mic Timeout",
            readinessFactory: { folderURL in
                let cleanedURL = folderURL.appendingPathComponent("microphone-cleaned.m4a")
                let renderTask = Task<MeetingCleanedMicrophoneRenderCompletion, Never> {
                    try? await Task.sleep(for: .seconds(2))
                    return .rendered(cleanedURL)
                }
                return (cleanedURL, .scheduled(outputURL: cleanedURL, task: renderTask))
            }
        )
        defer { try? FileManager.default.removeItem(at: recording.folderURL) }
        await mockSTT.configureSequence(results: meetingSourceSTTResults())
        let service = makeTranscriptionService(cleanedMicTimeoutSeconds: 0.05)

        _ = try await service.transcribeMeeting(recording: recording)

        let convertURLs = await mockAudio.convertURLs
        XCTAssertEqual(convertURLs, [recording.microphoneAudioURL, recording.systemAudioURL])
        XCTAssertDiagnosticLogContains(
            sessionID: recording.sessionID,
            reason: .rawTimeout
        )
    }

    func testTranscribeMeetingCancellationWhileWaitingForCleanedMicReturnsPromptly() async throws {
        let renderStarted = TestAsyncSignal()
        let renderRelease = TestAsyncSignal()
        let recording = try makeDualSourceMeetingRecording(
            displayName: "Cleaned Mic Cancelled",
            readinessFactory: { folderURL in
                let cleanedURL = folderURL.appendingPathComponent("microphone-cleaned.m4a")
                let renderTask = Task<MeetingCleanedMicrophoneRenderCompletion, Never> {
                    await renderStarted.signal()
                    await renderRelease.wait()
                    return .fallback(.rawRenderFailed)
                }
                return (cleanedURL, .scheduled(outputURL: cleanedURL, task: renderTask))
            }
        )
        defer { try? FileManager.default.removeItem(at: recording.folderURL) }
        defer { Task { await renderRelease.signal() } }
        await mockSTT.configureSequence(results: meetingSourceSTTResults())
        let service = makeTranscriptionService(cleanedMicTimeoutSeconds: 60)

        let task = Task {
            try await service.transcribeMeeting(recording: recording)
        }
        await renderStarted.wait()

        let cancelledAt = Date()
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected meeting transcription cancellation to throw.")
        } catch is CancellationError {
            XCTAssertLessThan(Date().timeIntervalSince(cancelledAt), 1)
        }

        let convertCallCount = await mockAudio.convertCallCount
        XCTAssertEqual(convertCallCount, 0)
    }

    func testTranscribeMeetingFallsBackToRawMicWhenCleanedArtifactIsInvalid() async throws {
        let recording = try makeDualSourceMeetingRecording(
            displayName: "Cleaned Mic Invalid",
            readinessFactory: { folderURL in
                let cleanedURL = folderURL.appendingPathComponent("microphone-cleaned.m4a")
                let renderTask = Task<MeetingCleanedMicrophoneRenderCompletion, Never> {
                    try? Data().write(to: cleanedURL)
                    return .rendered(cleanedURL)
                }
                return (cleanedURL, .scheduled(outputURL: cleanedURL, task: renderTask))
            }
        )
        defer { try? FileManager.default.removeItem(at: recording.folderURL) }
        await mockSTT.configureSequence(results: meetingSourceSTTResults())
        let service = makeTranscriptionService(cleanedMicTimeoutSeconds: 1)

        _ = try await service.transcribeMeeting(recording: recording)

        let convertURLs = await mockAudio.convertURLs
        XCTAssertEqual(convertURLs, [recording.microphoneAudioURL, recording.systemAudioURL])
        XCTAssertDiagnosticLogContains(
            sessionID: recording.sessionID,
            reason: .rawInvalidArtifact
        )
    }

    func testTranscribeMeetingFallsBackToRawMicWhenCleanedRenderFails() async throws {
        let recording = try makeDualSourceMeetingRecording(
            displayName: "Cleaned Mic Failed",
            readinessFactory: { folderURL in
                let cleanedURL = folderURL.appendingPathComponent("microphone-cleaned.m4a")
                let renderTask = Task<MeetingCleanedMicrophoneRenderCompletion, Never> {
                    .fallback(.rawRenderFailed)
                }
                return (cleanedURL, .scheduled(outputURL: cleanedURL, task: renderTask))
            }
        )
        defer { try? FileManager.default.removeItem(at: recording.folderURL) }
        await mockSTT.configureSequence(results: meetingSourceSTTResults())
        let service = makeTranscriptionService(cleanedMicTimeoutSeconds: 1)

        _ = try await service.transcribeMeeting(recording: recording)

        let convertURLs = await mockAudio.convertURLs
        XCTAssertEqual(convertURLs, [recording.microphoneAudioURL, recording.systemAudioURL])
        XCTAssertDiagnosticLogContains(
            sessionID: recording.sessionID,
            reason: .rawRenderFailed
        )
    }

    func testPrepareMeetingTranscriptionCreatesProcessingStubBeforeSTT() async throws {
        let meetingType = MeetingType(name: "Customer")
        try MeetingTypeRepository(dbQueue: dbManager.dbQueue).save(meetingType)
        let meetingTypeId = meetingType.id
        let startContext = MeetingStartContext(
            triggerKind: .manual,
            frontmostApplication: .init(
                bundleIdentifier: "com.apple.finder",
                localizedName: "Finder"
            ),
            sourceMode: .microphoneOnly
        )
        let recording = try makeOneSourceMeetingRecording(
            displayName: "Queued Meeting",
            startContext: startContext,
            meetingTypeId: meetingTypeId
        )
        defer { try? FileManager.default.removeItem(at: recording.folderURL) }

        let stub = try await service.prepareMeetingTranscription(recording: recording)
        let sttCallCount = await mockSTT.transcribeCallCount

        XCTAssertEqual(sttCallCount, 0)
        XCTAssertEqual(stub.fileName, "Queued Meeting")
        XCTAssertEqual(stub.filePath, recording.mixedAudioURL.path)
        XCTAssertEqual(stub.fileSizeBytes, 5)
        XCTAssertEqual(stub.durationMs, 3000)
        XCTAssertNil(stub.rawTranscript)
        XCTAssertEqual(stub.status, .processing)
        XCTAssertEqual(stub.sourceType, .meeting)
        XCTAssertEqual(stub.engine, SpeechEnginePreference.parakeet.rawValue)
        XCTAssertEqual(stub.meetingStartContext, startContext)
        XCTAssertEqual(stub.meetingTypeId, meetingTypeId)

        let fetched = try XCTUnwrap(transcriptionRepo.fetch(id: stub.id))
        XCTAssertEqual(fetched.status, .processing)
        XCTAssertEqual(fetched.filePath, recording.mixedAudioURL.path)
        XCTAssertEqual(fetched.meetingStartContext, startContext)
        XCTAssertEqual(fetched.meetingTypeId, meetingTypeId)
        XCTAssertEqual(try transcriptionRepo.count(), 1)
    }

    func testPrepareImportedMeetingPreservesHistoricalMetadataAndExplicitTitle() async throws {
        let startedAt = Date(timeIntervalSince1970: 1_650_000_000)
        let retentionStartedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let recording = try makeOneSourceMeetingRecording(
            displayName: "Fallback source name",
            startedAt: startedAt,
            audioRetentionStartedAt: retentionStartedAt,
            titleOverride: "Partnership discussion"
        )
        defer { try? FileManager.default.removeItem(at: recording.folderURL) }

        let stub = try await service.prepareMeetingTranscription(recording: recording)

        XCTAssertEqual(stub.createdAt, startedAt)
        XCTAssertEqual(stub.audioRetentionStartedAt, retentionStartedAt)
        XCTAssertEqual(stub.fileName, "Partnership discussion")
        XCTAssertEqual(stub.titleOverride, "Partnership discussion")
        let fetched = try XCTUnwrap(transcriptionRepo.fetch(id: stub.id))
        XCTAssertEqual(fetched.createdAt, startedAt)
        XCTAssertEqual(fetched.audioRetentionStartedAt, retentionStartedAt)
        XCTAssertEqual(fetched.fileName, "Partnership discussion")
        XCTAssertEqual(fetched.titleOverride, "Partnership discussion")
    }

    func testFinalizeMeetingWithoutLivePreviewUpdatesExistingStubWithFreshTranscript() async throws {
        let recording = try makeOneSourceMeetingRecording(displayName: "Queued Meeting")
        defer { try? FileManager.default.removeItem(at: recording.folderURL) }
        await mockSTT.configure(result: STTResult(
            text: "Queued meeting finished",
            words: [
                TimestampedWord(word: "Queued", startMs: 0, endMs: 250, confidence: 0.95),
                TimestampedWord(word: "meeting", startMs: 280, endMs: 520, confidence: 0.95),
                TimestampedWord(word: "finished", startMs: 560, endMs: 900, confidence: 0.95),
            ]
        ))

        XCTAssertNil(recording.previewSpeechEngine)
        let stub = try await service.prepareMeetingTranscription(recording: recording)
        XCTAssertNil(stub.rawTranscript)
        let result = try await service.finalizeMeetingTranscription(
            recording: recording,
            updating: stub.id,
            onProgress: nil
        )

        XCTAssertEqual(result.id, stub.id)
        XCTAssertEqual(result.status, .completed)
        XCTAssertEqual(result.rawTranscript, "Queued meeting finished")
        XCTAssertEqual(result.filePath, recording.mixedAudioURL.path)
        XCTAssertEqual(result.sourceType, .meeting)
        XCTAssertEqual(try transcriptionRepo.count(), 1)

        let fetched = try XCTUnwrap(transcriptionRepo.fetch(id: stub.id))
        XCTAssertEqual(fetched.status, .completed)
        XCTAssertEqual(fetched.rawTranscript, "Queued meeting finished")
        XCTAssertEqual(fetched.id, stub.id)
    }

    func testFinalizeMeetingPreservesExplicitlyClearedNotesOverStaleRecordingNotes() async throws {
        let recording = try makeOneSourceMeetingRecording(
            displayName: "Queued Meeting",
            userNotes: "Stale recording notes"
        )
        defer { try? FileManager.default.removeItem(at: recording.folderURL) }
        await mockSTT.configure(result: STTResult(text: "Retry finished"))

        let stub = try await service.prepareMeetingTranscription(recording: recording)
        XCTAssertEqual(stub.userNotes, "Stale recording notes")
        XCTAssertTrue(try transcriptionRepo.updateUserNotes(id: stub.id, userNotes: nil))

        let result = try await service.finalizeMeetingTranscription(
            recording: recording,
            updating: stub.id,
            onProgress: nil
        )

        XCTAssertNil(result.userNotes)
        XCTAssertNil(try transcriptionRepo.fetch(id: stub.id)?.userNotes)
    }

    func testFinalizeMeetingScoresPersistedSystemSpeakersAfterCompletion() async throws {
        let recording = try makeDualSourceMeetingRecording(displayName: "Voiceprint ordering")
        defer { try? FileManager.default.removeItem(at: recording.folderURL) }
        let (service, spy, embedding) = try await makeVoiceprintMeetingService()
        let stub = try await service.prepareMeetingTranscription(recording: recording)

        let completed = try await service.finalizeMeetingTranscription(
            recording: recording, updating: stub.id, onProgress: nil
        )

        let evaluations = await spy.evaluations
        XCTAssertEqual(evaluations.count, 1)
        let evaluation = try XCTUnwrap(evaluations.first)
        let persistedAtEvaluation = try XCTUnwrap(evaluation.persistedTranscription)
        XCTAssertEqual(evaluation.transcriptionId, stub.id)
        XCTAssertEqual(completed.id, stub.id)
        XCTAssertEqual(completed.status, .completed)
        XCTAssertEqual(persistedAtEvaluation.status, .completed)
        XCTAssertEqual(persistedAtEvaluation.rawTranscript, completed.rawTranscript)
        XCTAssertEqual(
            evaluation.fingerprint,
            SpeakerAttributionResolver.fingerprint(for: persistedAtEvaluation)
        )
        XCTAssertEqual(evaluation.fingerprint, SpeakerAttributionResolver.fingerprint(for: completed))
        XCTAssertNotEqual(evaluation.fingerprint, SpeakerAttributionResolver.fingerprint(for: stub))
        XCTAssertEqual(persistedAtEvaluation.speakers?.map(\.id), ["microphone", "system:S1"])
        XCTAssertEqual(evaluation.clusters, [SpeakerClusterObservation(
            speakerId: "system:S1", embedding: embedding, speechSeconds: 0.2, captureDomain: .system
        )])
        XCTAssertEqual(try transcriptionRepo.count(), 1)
    }

    func testVoiceprintEvaluationFailureDoesNotFailMeetingCompletion() async throws {
        let recording = try makeDualSourceMeetingRecording(displayName: "Voiceprint failure")
        defer { try? FileManager.default.removeItem(at: recording.folderURL) }
        let (service, spy, _) = try await makeVoiceprintMeetingService(throwOnEvaluate: true)

        let completed = try await service.transcribeMeeting(recording: recording)

        let evaluations = await spy.evaluations
        XCTAssertEqual(evaluations.count, 1)
        XCTAssertEqual(evaluations.first?.persistedTranscription?.status, .completed)
        XCTAssertEqual(completed.status, .completed)
        let persisted = try XCTUnwrap(transcriptionRepo.fetch(id: completed.id))
        XCTAssertEqual(persisted.status, .completed)
        XCTAssertEqual(persisted.rawTranscript, completed.rawTranscript)
        XCTAssertEqual(try transcriptionRepo.count(), 1)
    }

    func testPartialMeetingKeepsCompletedStatusAndPersistsPlayableDuration() async throws {
        let alignment = MeetingSourceAlignment(
            meetingOriginHostTime: 100,
            microphone: .init(
                firstHostTime: 100,
                lastHostTime: 200,
                startOffsetMs: 0,
                writtenFrameCount: 48_000,
                sampleRate: 48_000
            ),
            system: nil
        )
        let report = MeetingCaptureReport(
            sourceMode: .microphoneOnly,
            sourceAlignment: alignment,
            elapsedDurationMs: 100_000
        )
        let recording = try makeOneSourceMeetingRecording(
            displayName: "Partial Meeting",
            captureReport: report,
            durationSeconds: 1
        )
        defer { try? FileManager.default.removeItem(at: recording.folderURL) }
        await mockSTT.configure(result: STTResult(
            text: "Only the captured minute is available",
            words: [
                TimestampedWord(word: "Only", startMs: 0, endMs: 300, confidence: 0.95),
                TimestampedWord(word: "available", startMs: 700, endMs: 1_500, confidence: 0.95),
            ]
        ))

        let stub = try await service.prepareMeetingTranscription(recording: recording)
        XCTAssertEqual(stub.durationMs, 1_000)
        XCTAssertEqual(stub.meetingCaptureReport, report)

        let completed = try await service.finalizeMeetingTranscription(
            recording: recording,
            updating: stub.id
        )

        XCTAssertEqual(completed.status, .completed)
        XCTAssertEqual(completed.durationMs, 1_000)
        XCTAssertEqual(completed.meetingCaptureReport, report)
        let fetched = try XCTUnwrap(transcriptionRepo.fetch(id: stub.id))
        XCTAssertEqual(fetched.status, .completed)
        XCTAssertEqual(fetched.durationMs, 1_000)
        XCTAssertEqual(fetched.meetingCaptureReport, report)
    }

    func testTranscribeMeetingSkipsAIFormatterWhenRawTranscriptIsEmpty() async throws {
        await mockSTT.configure(result: STTResult(text: ""))
        let llm = MockLLMService()
        let assistantReply = "Please provide the raw transcript you would like me to clean."
        llm.formatTranscriptResult = assistantReply
        let service = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            llmService: llm,
            llmRunRepo: llmRunRepo,
            shouldUseAIFormatter: { true },
            meetingAutomationHookRunner: nil
        )
        let recording = try makeOneSourceMeetingRecording(displayName: "Silent Meeting")
        defer { try? FileManager.default.removeItem(at: recording.folderURL) }

        let result = try await service.transcribeMeeting(recording: recording)

        XCTAssertEqual(result.rawTranscript, "")
        XCTAssertNil(result.cleanTranscript)
        XCTAssertEqual(llm.formatTranscriptCallCount, 0)
        XCTAssertTrue(try llmRunRepo.fetchForTranscription(id: result.id).isEmpty)

        let persisted = try XCTUnwrap(transcriptionRepo.fetch(id: result.id))
        XCTAssertEqual(persisted.rawTranscript, "")
        XCTAssertNil(persisted.cleanTranscript)

        let transcriptURL = recording.folderURL.appendingPathComponent(
            MeetingArtifactStore.transcriptFileName
        )
        let transcriptData = try Data(contentsOf: transcriptURL)
        let transcriptJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: transcriptData) as? [String: Any]
        )
        XCTAssertEqual(transcriptJSON["transcript"] as? String, "")

        let markdownURL = recording.folderURL.appendingPathComponent(
            MeetingArtifactStore.markdownFileName
        )
        let markdown = try String(contentsOf: markdownURL, encoding: .utf8)
        XCTAssertTrue(markdown.contains("## Transcript"))
        XCTAssertFalse(markdown.contains(assistantReply))
    }

    func testTranscribeMeetingAppliesEnabledCustomWordsToTextAndWordTokens() async throws {
        // Seed the user's Vocabulary with company-context corrections (issue #550).
        let dbManager = try DatabaseManager()
        let transcriptionRepo = TranscriptionRepository(dbQueue: dbManager.dbQueue)
        let customWordRepo = CustomWordRepository(dbQueue: dbManager.dbQueue)
        try customWordRepo.save(CustomWord(word: "acme", replacement: "ACME Corporation"))
        try customWordRepo.save(CustomWord(word: "kubernetes", replacement: "Kubernetes (K8s)"))
        try customWordRepo.save(CustomWord(word: "ignored", replacement: "SHOULD-NOT-APPEAR", isEnabled: false))

        let service = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            customWordRepo: customWordRepo
        )

        let recordingFolder = URL(fileURLWithPath: AppPaths.tempDir)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: recordingFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: recordingFolder) }
        let mixedURL = recordingFolder.appendingPathComponent("meeting-playback.m4a")
        let microphoneURL = recordingFolder.appendingPathComponent("microphone-raw.m4a")
        let systemURL = recordingFolder.appendingPathComponent("system-raw.m4a")
        XCTAssertTrue(FileManager.default.createFile(atPath: mixedURL.path, contents: Data("mixed".utf8)))
        XCTAssertTrue(FileManager.default.createFile(atPath: microphoneURL.path, contents: Data("microphone".utf8)))
        XCTAssertTrue(FileManager.default.createFile(atPath: systemURL.path, contents: Data("system".utf8)))

        // Mic source says "acme"; system source says "kubernetes" — both raw STT.
        await mockSTT.configureSequence(results: [
            STTResult(text: "sync with acme", words: [
                TimestampedWord(word: "sync", startMs: 50, endMs: 260, confidence: 0.9),
                TimestampedWord(word: "with", startMs: 300, endMs: 420, confidence: 0.9),
                TimestampedWord(word: "acme", startMs: 440, endMs: 700, confidence: 0.9),
            ]),
            STTResult(text: "kubernetes rollout", words: [
                TimestampedWord(word: "kubernetes", startMs: 20, endMs: 360, confidence: 0.9),
                TimestampedWord(word: "rollout", startMs: 400, endMs: 640, confidence: 0.9),
            ]),
        ])

        let recording = MeetingRecordingOutput(
            sessionID: UUID(),
            displayName: "Vocab Meeting",
            folderURL: recordingFolder,
            mixedAudioURL: mixedURL,
            microphoneAudioURL: microphoneURL,
            systemAudioURL: systemURL,
            durationSeconds: 1.5,
            sourceAlignment: MeetingSourceAlignment(
                meetingOriginHostTime: nil,
                microphone: .init(firstHostTime: nil, lastHostTime: nil, startOffsetMs: 0, writtenFrameCount: 24_000, sampleRate: 48_000),
                system: .init(firstHostTime: nil, lastHostTime: nil, startOffsetMs: 900, writtenFrameCount: 24_000, sampleRate: 48_000)
            )
        )

        let result = try await service.transcribeMeeting(recording: recording)

        // Plain transcript is corrected.
        let raw = try XCTUnwrap(result.rawTranscript)
        XCTAssertTrue(raw.contains("ACME Corporation"), "rawTranscript should correct 'acme'; got: \(raw)")
        XCTAssertTrue(raw.contains("Kubernetes (K8s)"), "rawTranscript should correct 'kubernetes'; got: \(raw)")

        // Word tokens — the surface the speaker-segmented view and SRT/VTT/speaker
        // exports read from — are corrected too, and were raw before this change.
        let words = try XCTUnwrap(result.wordTimestamps)
        let wordStrings = words.map(\.word)
        XCTAssertTrue(wordStrings.contains("ACME Corporation"))
        XCTAssertTrue(wordStrings.contains("Kubernetes (K8s)"))
        XCTAssertFalse(wordStrings.contains("acme"))
        XCTAssertFalse(wordStrings.contains("kubernetes"))

        // Timestamps and speaker attribution survive the correction.
        let acme = try XCTUnwrap(words.first { $0.word == "ACME Corporation" })
        XCTAssertEqual(acme.startMs, 440)
        XCTAssertEqual(acme.endMs, 700)
        XCTAssertEqual(acme.speakerId, "microphone")
        let k8s = try XCTUnwrap(words.first { $0.word == "Kubernetes (K8s)" })
        XCTAssertEqual(k8s.startMs, 920) // 20 + 900ms system offset
        XCTAssertEqual(k8s.speakerId, "system")

        // Corrections are persisted, not just returned.
        let fetched = try XCTUnwrap(transcriptionRepo.fetch(id: result.id))
        XCTAssertEqual(
            fetched.wordTimestamps?.first { $0.word == "ACME Corporation" }?.speakerId,
            "microphone"
        )
    }

    func testTranscribeMeetingAutoGeneratesTitleForFallbackDisplayName() async throws {
        let transcript = "We reviewed the product roadmap launch plan, customer onboarding risks, and next milestones for the mobile beta release."
        await mockSTT.configure(result: STTResult(
            text: transcript,
            words: timestampedWords(from: transcript)
        ))
        let llm = MockLLMService()
        let generatedTitle = "Plan for the next phase of the 2027 rollout"
        llm.summarizeResult = generatedTitle
        let service = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            llmService: llm,
            shouldAutoGenerateMeetingTitles: { true },
            meetingArtifactStore: nil,
            meetingAutomationHookRunner: nil
        )
        let recording = try makeOneSourceMeetingRecording(displayName: "Meeting Jun 17, 2026 at 09:59")
        defer { try? FileManager.default.removeItem(at: recording.folderURL) }

        let result = try await service.transcribeMeeting(recording: recording)

        XCTAssertEqual(result.fileName, generatedTitle)
        XCTAssertEqual(result.derivedTitle, generatedTitle)
        XCTAssertEqual(try transcriptionRepo.fetch(id: result.id)?.fileName, generatedTitle)
        XCTAssertEqual(try transcriptionRepo.fetch(id: result.id)?.derivedTitle, generatedTitle)
        XCTAssertEqual(llm.summarizeCallCount, 1)
        XCTAssertEqual(llm.lastSummaryTranscript, transcript)
        XCTAssertTrue(llm.lastSummarySystemPrompt?.contains("Generate a concise title") ?? false)
    }

    func testTranscribeMeetingSkipsAutoTitleWhenSettingDisabled() async throws {
        let transcript = "We reviewed the product roadmap launch plan, customer onboarding risks, and next milestones for the mobile beta release."
        await mockSTT.configure(result: STTResult(
            text: transcript,
            words: timestampedWords(from: transcript)
        ))
        let llm = MockLLMService()
        llm.summarizeResult = "Product Roadmap Review"
        let service = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            llmService: llm,
            shouldAutoGenerateMeetingTitles: { false },
            meetingArtifactStore: nil,
            meetingAutomationHookRunner: nil
        )
        let recording = try makeOneSourceMeetingRecording(displayName: "Meeting Jun 17, 2026 at 09:59")
        defer { try? FileManager.default.removeItem(at: recording.folderURL) }

        let result = try await service.transcribeMeeting(recording: recording)

        XCTAssertEqual(result.fileName, "Meeting Jun 17, 2026 at 09:59")
        XCTAssertEqual(llm.summarizeCallCount, 0)
    }

    func testTranscribeMeetingKeepsFallbackTitleWhenGeneratedTitleIsGeneric() async throws {
        let transcript = "We reviewed the product roadmap launch plan, customer onboarding risks, and next milestones for the mobile beta release."
        await mockSTT.configure(result: STTResult(
            text: transcript,
            words: timestampedWords(from: transcript)
        ))
        let llm = MockLLMService()
        llm.summarizeResult = "Meeting"
        let service = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            llmService: llm,
            shouldAutoGenerateMeetingTitles: { true },
            meetingArtifactStore: nil,
            meetingAutomationHookRunner: nil
        )
        let recording = try makeOneSourceMeetingRecording(displayName: "Meeting Jun 17, 2026 at 09:59")
        defer { try? FileManager.default.removeItem(at: recording.folderURL) }

        let result = try await service.transcribeMeeting(recording: recording)

        XCTAssertEqual(result.fileName, "Meeting Jun 17, 2026 at 09:59")
        XCTAssertEqual(llm.summarizeCallCount, 1)
    }

    func testTranscribeMeetingDoesNotReplaceCalendarOrCustomTitle() async throws {
        let transcript = "We reviewed the product roadmap launch plan, customer onboarding risks, and next milestones for the mobile beta release."
        await mockSTT.configure(result: STTResult(
            text: transcript,
            words: timestampedWords(from: transcript)
        ))
        let llm = MockLLMService()
        llm.summarizeResult = "Product Roadmap Review"
        let service = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            llmService: llm,
            shouldAutoGenerateMeetingTitles: { true },
            meetingArtifactStore: nil,
            meetingAutomationHookRunner: nil
        )
        let recording = try makeOneSourceMeetingRecording(displayName: "Customer Expansion Review")
        defer { try? FileManager.default.removeItem(at: recording.folderURL) }

        let result = try await service.transcribeMeeting(recording: recording)

        XCTAssertEqual(result.fileName, "Customer Expansion Review")
        XCTAssertEqual(llm.summarizeCallCount, 0)
    }

    func testTranscribeMeetingProtectsCalendarTitlesThatResembleFallbacks() async throws {
        let transcript = "We reviewed the product roadmap launch plan, customer onboarding risks, and next milestones for the mobile beta release."
        await mockSTT.configure(result: STTResult(text: transcript, words: timestampedWords(from: transcript)))

        for (calendarTitle, usesCalendarTitle) in [
            ("Meeting May Hiring Plan", true), ("Meeting at 10:00", true), ("Meeting 6/17/2026", true),
            ("Unrelated Planning", false), ("  \n  ", false),
            ("Meeting Jun 17, 2026 at 09:59", false),
        ] {
            let llm = MockLLMService()
            llm.summarizeResult = "Product Roadmap Review"
            let service = TranscriptionService(
                audioProcessor: mockAudio, sttTranscriber: mockSTT, transcriptionRepo: transcriptionRepo,
                llmService: llm, shouldAutoGenerateMeetingTitles: { true },
                meetingArtifactStore: nil, meetingAutomationHookRunner: nil
            )
            var snapshot = makeCalendarSnapshot(attendeeCount: 1)
            snapshot.title = calendarTitle
            snapshot.confidence = usesCalendarTitle ? .confirmed : .probable
            let name = usesCalendarTitle ? calendarTitle : "Meeting Jun 17, 2026 at 09:59"
            let recording = try makeOneSourceMeetingRecording(displayName: name, calendarEventSnapshot: snapshot)
            defer { try? FileManager.default.removeItem(at: recording.folderURL) }

            let result = try await service.transcribeMeeting(recording: recording)

            let expectedTitle = usesCalendarTitle ? calendarTitle : llm.summarizeResult
            XCTAssertEqual(result.fileName, expectedTitle, calendarTitle)
            let saved = try XCTUnwrap(transcriptionRepo.fetch(id: result.id))
            XCTAssertEqual(saved.fileName, expectedTitle, calendarTitle)
            XCTAssertEqual(saved.calendarEventSnapshot?.title, calendarTitle)
            XCTAssertEqual(llm.summarizeCallCount, usesCalendarTitle ? 0 : 1, calendarTitle)
        }
    }

    func testTranscribeMeetingUsesCapturedSpeechEngineSelection() async throws {
        let recordingFolder = URL(fileURLWithPath: AppPaths.tempDir)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: recordingFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: recordingFolder) }

        let mixedURL = recordingFolder.appendingPathComponent("meeting-playback.m4a")
        let microphoneURL = recordingFolder.appendingPathComponent("microphone-raw.m4a")
        XCTAssertTrue(FileManager.default.createFile(atPath: mixedURL.path, contents: Data("mixed".utf8)))
        XCTAssertTrue(FileManager.default.createFile(atPath: microphoneURL.path, contents: Data("microphone".utf8)))

        await mockSTT.configure(result: STTResult(
            text: "안녕하세요",
            words: [
                TimestampedWord(word: "안녕하세요", startMs: 0, endMs: 700, confidence: 0.9),
            ],
            language: "ko"
        ))

        let recording = MeetingRecordingOutput(
            sessionID: UUID(),
            displayName: "Korean Meeting",
            folderURL: recordingFolder,
            mixedAudioURL: mixedURL,
            microphoneAudioURL: microphoneURL,
            systemAudioURL: recordingFolder.appendingPathComponent("system-raw.m4a"),
            durationSeconds: 1.0,
            sourceAlignment: MeetingSourceAlignment(
                meetingOriginHostTime: nil,
                microphone: .init(firstHostTime: nil, lastHostTime: nil, startOffsetMs: 0, writtenFrameCount: 24_000, sampleRate: 48_000),
                system: nil
            ),
            speechEngine: SpeechEngineSelection(engine: .whisper, language: "KO")
        )

        _ = try await service.transcribeMeeting(recording: recording)

        let selections = await mockSTT.speechEngineSelections
        XCTAssertEqual(selections, [SpeechEngineSelection(engine: .whisper, language: "ko")])
    }

    func testMissingCapturedFinalModelFailsWithoutFallbackAndKeepsMeetingRetryable() async throws {
        let recordingFolder = URL(fileURLWithPath: AppPaths.tempDir)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: recordingFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: recordingFolder) }

        let mixedURL = recordingFolder.appendingPathComponent("meeting-playback.m4a")
        let microphoneURL = recordingFolder.appendingPathComponent("microphone-raw.m4a")
        XCTAssertTrue(FileManager.default.createFile(atPath: mixedURL.path, contents: Data("mixed".utf8)))
        XCTAssertTrue(FileManager.default.createFile(atPath: microphoneURL.path, contents: Data("microphone".utf8)))
        await mockSTT.configure(error: STTError.modelNotLoaded)

        let finalSelection = SpeechEngineSelection(engine: .cohere, language: "fr")
        let recording = MeetingRecordingOutput(
            sessionID: UUID(),
            displayName: "Captured Cohere Meeting",
            folderURL: recordingFolder,
            mixedAudioURL: mixedURL,
            microphoneAudioURL: microphoneURL,
            systemAudioURL: recordingFolder.appendingPathComponent("system-raw.m4a"),
            durationSeconds: 1.0,
            sourceAlignment: MeetingSourceAlignment(
                meetingOriginHostTime: nil,
                microphone: .init(
                    firstHostTime: nil, lastHostTime: nil, startOffsetMs: 0, writtenFrameCount: 24_000,
                    sampleRate: 48_000),
                system: nil
            ),
            speechEngine: finalSelection,
            previewSpeechEngine: SpeechEngineSelection(engine: .parakeet)
        )

        do {
            _ = try await service.transcribeMeeting(recording: recording)
            XCTFail("Expected the missing captured final model to fail")
        } catch let error as STTError {
            guard case .modelNotLoaded = error else {
                return XCTFail("Unexpected STT error: \(error)")
            }
        }

        let selections = await mockSTT.speechEngineSelections
        XCTAssertEqual(selections, [finalSelection])
        let saved = try XCTUnwrap(try transcriptionRepo.fetchAll(limit: nil).first)
        XCTAssertEqual(saved.status, .error)
        XCTAssertEqual(saved.errorMessage, STTError.modelNotLoaded.localizedDescription)
        XCTAssertTrue(FileManager.default.fileExists(atPath: mixedURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: microphoneURL.path))
    }

    func testRetranscribeMeetingCanOverrideCapturedSpeechEngineForOneRun() async throws {
        let recordingFolder = URL(fileURLWithPath: AppPaths.tempDir)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: recordingFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: recordingFolder) }

        let mixedURL = recordingFolder.appendingPathComponent("meeting-playback.m4a")
        let microphoneURL = recordingFolder.appendingPathComponent("microphone-raw.m4a")
        XCTAssertTrue(FileManager.default.createFile(atPath: mixedURL.path, contents: Data("mixed".utf8)))
        XCTAssertTrue(FileManager.default.createFile(atPath: microphoneURL.path, contents: Data("microphone".utf8)))

        await mockSTT.configure(result: STTResult(
            text: "Retried with Parakeet",
            words: [
                TimestampedWord(word: "Retried", startMs: 0, endMs: 400, confidence: 0.9),
            ],
            language: "en"
        ))

        let recording = MeetingRecordingOutput(
            sessionID: UUID(),
            displayName: "Korean Meeting",
            folderURL: recordingFolder,
            mixedAudioURL: mixedURL,
            microphoneAudioURL: microphoneURL,
            systemAudioURL: recordingFolder.appendingPathComponent("system-raw.m4a"),
            durationSeconds: 1.0,
            sourceAlignment: MeetingSourceAlignment(
                meetingOriginHostTime: nil,
                microphone: .init(firstHostTime: nil, lastHostTime: nil, startOffsetMs: 0, writtenFrameCount: 24_000, sampleRate: 48_000),
                system: nil
            ),
            speechEngine: SpeechEngineSelection(engine: .whisper, language: "ko")
        )
        let original = Transcription(
            fileName: "Korean Meeting",
            filePath: mixedURL.path,
            status: .completed,
            sourceType: .meeting
        )

        try transcriptionRepo.save(original)

        _ = try await service.retranscribeMeeting(
            existing: original,
            recording: recording,
            speechEngineOverride: SpeechEngineSelection(engine: .parakeet)
        )

        let selections = await mockSTT.speechEngineSelections
        XCTAssertEqual(selections, [SpeechEngineSelection(engine: .parakeet)])
        XCTAssertEqual(recording.speechEngine, SpeechEngineSelection(engine: .whisper, language: "ko"))
    }

    func testRetranscribeMeetingWithoutCapturedSpeechEngineUsesCurrentRouting() async throws {
        let selection = SpeechEngineSelection(engine: .cohere, language: "fr")
        service = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            segmentRepo: segmentRepo,
            fileSpeechEngineSelection: { selection }
        )
        let recordingFolder = URL(fileURLWithPath: AppPaths.tempDir)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: recordingFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: recordingFolder) }

        let mixedURL = recordingFolder.appendingPathComponent("meeting-playback.m4a")
        let microphoneURL = recordingFolder.appendingPathComponent("microphone-raw.m4a")
        XCTAssertTrue(FileManager.default.createFile(atPath: mixedURL.path, contents: Data("mixed".utf8)))
        XCTAssertTrue(FileManager.default.createFile(atPath: microphoneURL.path, contents: Data("microphone".utf8)))

        await mockSTT.configure(result: STTResult(
            text: "Legacy rerun",
            words: [
                TimestampedWord(word: "Legacy", startMs: 0, endMs: 400, confidence: 0.9),
            ]
        ))

        let recording = MeetingRecordingOutput(
            sessionID: UUID(),
            displayName: "Legacy Meeting",
            folderURL: recordingFolder,
            mixedAudioURL: mixedURL,
            microphoneAudioURL: microphoneURL,
            systemAudioURL: recordingFolder.appendingPathComponent("system-raw.m4a"),
            durationSeconds: 1.0,
            sourceAlignment: MeetingSourceAlignment(
                meetingOriginHostTime: nil,
                microphone: .init(firstHostTime: nil, lastHostTime: nil, startOffsetMs: 0, writtenFrameCount: 24_000, sampleRate: 48_000),
                system: nil
            ),
            speechEngine: SpeechEngineSelection(engine: .parakeet),
            speechEngineWasCaptured: false
        )
        let original = Transcription(
            fileName: "Legacy Meeting",
            filePath: mixedURL.path,
            status: .completed,
            sourceType: .meeting
        )

        try transcriptionRepo.save(original)

        _ = try await service.retranscribeMeeting(existing: original, recording: recording)

        let selections = await mockSTT.speechEngineSelections
        XCTAssertEqual(selections, [selection])
    }

    func testRetranscribeMeetingMaterializesExistingPromptResults() async throws {
        let recordingFolder = URL(fileURLWithPath: AppPaths.tempDir)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: recordingFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: recordingFolder) }

        let mixedURL = recordingFolder.appendingPathComponent("meeting-playback.m4a")
        let microphoneURL = recordingFolder.appendingPathComponent("microphone-raw.m4a")
        XCTAssertTrue(FileManager.default.createFile(atPath: mixedURL.path, contents: Data("mixed".utf8)))
        XCTAssertTrue(FileManager.default.createFile(atPath: microphoneURL.path, contents: Data("microphone".utf8)))

        let original = Transcription(
            fileName: "Prompt Result Meeting",
            filePath: mixedURL.path,
            rawTranscript: "Old text",
            status: .completed,
            sourceType: .meeting
        )
        try transcriptionRepo.save(original)
        try promptResultRepo.save(PromptResult(
            transcriptionId: original.id,
            promptName: "Action Items",
            promptContent: "Extract action items.",
            content: "Ship the artifact refresh.",
            userNotesSnapshot: "Focus on follow-through."
        ))

        await mockSTT.configure(result: STTResult(
            text: "Fresh text",
            words: [
                TimestampedWord(word: "Fresh", startMs: 0, endMs: 300, confidence: 0.9),
                TimestampedWord(word: "text", startMs: 320, endMs: 520, confidence: 0.9),
            ]
        ))

        let artifactStore = CapturingMeetingArtifactStore()
        let service = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            promptResultRepo: promptResultRepo,
            meetingArtifactStore: artifactStore,
            meetingAutomationHookRunner: nil
        )
        let recording = MeetingRecordingOutput(
            sessionID: UUID(),
            displayName: "Prompt Result Meeting",
            folderURL: recordingFolder,
            mixedAudioURL: mixedURL,
            microphoneAudioURL: microphoneURL,
            systemAudioURL: recordingFolder.appendingPathComponent("system-raw.m4a"),
            durationSeconds: 1.0,
            sourceAlignment: MeetingSourceAlignment(
                meetingOriginHostTime: nil,
                microphone: .init(firstHostTime: nil, lastHostTime: nil, startOffsetMs: 0, writtenFrameCount: 24_000, sampleRate: 48_000),
                system: nil
            )
        )

        let result = try await service.retranscribeMeeting(existing: original, recording: recording)

        XCTAssertEqual(result.id, original.id)
        let capturedTranscription = await artifactStore.capturedTranscription
        let capturedPromptResults = await artifactStore.capturedPromptResults
        XCTAssertEqual(capturedTranscription?.id, original.id)
        XCTAssertEqual(capturedPromptResults.count, 1)
        XCTAssertEqual(capturedPromptResults.first?.promptName, "Action Items")
        XCTAssertEqual(capturedPromptResults.first?.content, "Ship the artifact refresh.")
    }

    func testRetranscribeMeetingMintsNewTranscriptSegmentIDs() async throws {
        let recording = try makeOneSourceMeetingRecording(displayName: "Segment Rerun")
        defer { try? FileManager.default.removeItem(at: recording.folderURL) }

        let oldSegmentID = UUID(uuidString: "55555555-5555-5555-5555-555555555555")!
        let original = Transcription(
            fileName: "Segment Rerun",
            filePath: recording.mixedAudioURL.path,
            rawTranscript: "Old segment.",
            wordTimestamps: [
                WordTimestamp(word: "Old", startMs: 0, endMs: 200, confidence: 0.9, speakerId: "microphone"),
            ],
            transcriptSegments: [
                TranscriptSegmentRecord(
                    id: oldSegmentID,
                    startMs: 0,
                    endMs: 200,
                    speakerId: "microphone",
                    speakerLabel: "Me",
                    text: "Old",
                    wordRange: TranscriptSegmentWordRange(startIndex: 0, endIndexExclusive: 1)
                ),
            ],
            status: .completed,
            sourceType: .meeting
        )
        try transcriptionRepo.save(original)
        await mockSTT.configure(result: STTResult(
            text: "Fresh segment",
            words: [
                TimestampedWord(word: "Fresh", startMs: 0, endMs: 300, confidence: 0.9),
                TimestampedWord(word: "segment", startMs: 320, endMs: 620, confidence: 0.9),
            ]
        ))
        let service = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            segmentRepo: segmentRepo,
            meetingArtifactStore: nil,
            meetingAutomationHookRunner: nil
        )

        let result = try await service.retranscribeMeeting(existing: original, recording: recording)

        XCTAssertEqual(result.id, original.id)
        let segment = try XCTUnwrap(result.transcriptSegments?.first)
        XCTAssertNotEqual(segment.id, oldSegmentID)
        XCTAssertEqual(segment.text, "Fresh segment")
        XCTAssertEqual(segment.speakerId, "microphone")
        XCTAssertEqual(segment.speakerLabel, "Me")
        XCTAssertEqual(segment.wordRange, TranscriptSegmentWordRange(startIndex: 0, endIndexExclusive: 2))

        let fetched = try XCTUnwrap(transcriptionRepo.fetch(id: original.id))
        XCTAssertEqual(fetched.transcriptSegments?.first?.id, segment.id)
        XCTAssertNotEqual(fetched.transcriptSegments?.first?.id, oldSegmentID)
        let indexedText: [String] = try segmentRepo.fetch(transcriptionId: original.id).map(\.text)
        XCTAssertEqual(indexedText, ["Fresh segment"])
    }

    func testTranscribeMeetingFailsWhenCapturedSpeechEngineCannotBeRouted() async throws {
        let recordingFolder = URL(fileURLWithPath: AppPaths.tempDir)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: recordingFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: recordingFolder) }

        let mixedURL = recordingFolder.appendingPathComponent("meeting-playback.m4a")
        let microphoneURL = recordingFolder.appendingPathComponent("microphone-raw.m4a")
        XCTAssertTrue(FileManager.default.createFile(atPath: mixedURL.path, contents: Data("mixed".utf8)))
        XCTAssertTrue(FileManager.default.createFile(atPath: microphoneURL.path, contents: Data("microphone".utf8)))

        let service = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: NonRoutedSTTTranscriber(),
            transcriptionRepo: transcriptionRepo
        )
        let recording = MeetingRecordingOutput(
            sessionID: UUID(),
            displayName: "Korean Meeting",
            folderURL: recordingFolder,
            mixedAudioURL: mixedURL,
            microphoneAudioURL: microphoneURL,
            systemAudioURL: recordingFolder.appendingPathComponent("system-raw.m4a"),
            durationSeconds: 1.0,
            sourceAlignment: MeetingSourceAlignment(
                meetingOriginHostTime: nil,
                microphone: .init(firstHostTime: nil, lastHostTime: nil, startOffsetMs: 0, writtenFrameCount: 24_000, sampleRate: 48_000),
                system: nil
            ),
            speechEngine: SpeechEngineSelection(engine: .whisper, language: "ko")
        )

        do {
            _ = try await service.transcribeMeeting(recording: recording)
            XCTFail("Expected pinned speech engine routing to fail for a non-routed transcriber")
        } catch let error as STTError {
            guard case .engineStartFailed(let reason) = error else {
                return XCTFail("Unexpected STT error: \(error)")
            }
            XCTAssertTrue(reason.contains("Pinned whisper speech engine"))
        }
    }

    func testTranscribeMeetingAppliesOptionalSystemDiarizationAdditively() async throws {
        let recordingFolder = URL(fileURLWithPath: AppPaths.tempDir)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: recordingFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: recordingFolder) }

        let mixedURL = recordingFolder.appendingPathComponent("meeting-playback.m4a")
        let microphoneURL = recordingFolder.appendingPathComponent("microphone-raw.m4a")
        let systemURL = recordingFolder.appendingPathComponent("system-raw.m4a")
        XCTAssertTrue(FileManager.default.createFile(atPath: mixedURL.path, contents: Data("mixed".utf8)))
        XCTAssertTrue(FileManager.default.createFile(atPath: microphoneURL.path, contents: Data("microphone".utf8)))
        XCTAssertTrue(FileManager.default.createFile(atPath: systemURL.path, contents: Data("system".utf8)))

        await mockSTT.configureSequence(results: [
            STTResult(
                text: "Hello",
                words: [
                    TimestampedWord(word: "Hello", startMs: 0, endMs: 240, confidence: 0.9),
                ]
            ),
            STTResult(
                text: "Sounds good",
                words: [
                    TimestampedWord(word: "Sounds", startMs: 0, endMs: 240, confidence: 0.9),
                    TimestampedWord(word: "good", startMs: 260, endMs: 520, confidence: 0.9),
                ]
            ),
        ])

        let diarization = MockDiarizationService()
        await diarization.configure(result: MacParakeetDiarizationResult(
            segments: [
                SpeakerSegment(speakerId: "S1", startMs: 0, endMs: 240),
                SpeakerSegment(speakerId: "S2", startMs: 260, endMs: 520),
            ],
            speakerCount: 2,
            speakers: [
                SpeakerInfo(id: "S1", label: "Speaker 1"),
                SpeakerInfo(id: "S2", label: "Speaker 2"),
            ]
        ))

        let service = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            shouldDiarize: { true },
            diarizationService: diarization
        )

        let recording = MeetingRecordingOutput(
            sessionID: UUID(),
            displayName: "Meeting Demo",
            folderURL: recordingFolder,
            mixedAudioURL: mixedURL,
            microphoneAudioURL: microphoneURL,
            systemAudioURL: systemURL,
            durationSeconds: 1.5,
            sourceAlignment: MeetingSourceAlignment(
                meetingOriginHostTime: nil,
                microphone: .init(firstHostTime: nil, lastHostTime: nil, startOffsetMs: 0, writtenFrameCount: 24_000, sampleRate: 48_000),
                system: .init(firstHostTime: nil, lastHostTime: nil, startOffsetMs: 900, writtenFrameCount: 24_000, sampleRate: 48_000)
            )
        )

        let result = try await service.transcribeMeeting(recording: recording)
        let diarizeCalled = await diarization.diarizeCalled

        XCTAssertTrue(diarizeCalled)
        XCTAssertEqual(result.speakerCount, 3)
        XCTAssertEqual(result.speakers, [
            SpeakerInfo(id: "microphone", label: "Me"),
            SpeakerInfo(id: "system:S1", label: "Others 1"),
            SpeakerInfo(id: "system:S2", label: "Others 2"),
        ])
        XCTAssertEqual(result.wordTimestamps?.map(\.speakerId), ["microphone", "system:S1", "system:S2"])
        XCTAssertEqual(result.diarizationSegments, [
            DiarizationSegmentRecord(speakerId: "microphone", startMs: 0, endMs: 240),
            DiarizationSegmentRecord(speakerId: "system:S1", startMs: 900, endMs: 1140),
            DiarizationSegmentRecord(speakerId: "system:S2", startMs: 1160, endMs: 1420),
        ])
    }

    func testTranscribeMeetingPassesAttendeeBoundsToDiarizer() async throws {
        let recordingFolder = URL(fileURLWithPath: AppPaths.tempDir)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: recordingFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: recordingFolder) }
        let recording = try makeDualSourceMeetingRecording(
            displayName: "Meeting With Three Attendees",
            folderURL: recordingFolder,
            calendarEventSnapshot: makeCalendarSnapshot(attendeeCount: 3)
        )

        await mockSTT.configureSequence(results: meetingSourceSTTResults())

        let diarization = MockDiarizationService()
        await diarization.configure(result: MacParakeetDiarizationResult(
            segments: [SpeakerSegment(speakerId: "S1", startMs: 0, endMs: 200)],
            speakerCount: 1,
            speakers: [SpeakerInfo(id: "S1", label: "Speaker 1")]
        ))

        let service = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            shouldDiarizeMeetings: { true },
            diarizationService: diarization
        )

        _ = try await service.transcribeMeeting(recording: recording)

        // Three remote attendees: min 1 (never forces clusters), max n + 1.
        let constraints = await diarization.receivedSpeakerConstraints
        XCTAssertEqual(constraints, [.range(min: 1, max: 4)])
    }

    func testTranscribeMeetingWithOneAttendeeStillRunsDiarizerCappedAtTwo() async throws {
        let recordingFolder = URL(fileURLWithPath: AppPaths.tempDir)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: recordingFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: recordingFolder) }
        let recording = try makeDualSourceMeetingRecording(
            displayName: "One On One",
            folderURL: recordingFolder,
            calendarEventSnapshot: makeCalendarSnapshot(attendeeCount: 1)
        )

        await mockSTT.configureSequence(results: meetingSourceSTTResults())

        let diarization = MockDiarizationService()
        let service = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            shouldDiarizeMeetings: { true },
            diarizationService: diarization
        )

        _ = try await service.transcribeMeeting(recording: recording)

        let diarizeCalled = await diarization.diarizeCalled
        XCTAssertTrue(diarizeCalled, "a 1:1 invite still clusters; an uninvited second voice must stay separable")
        let constraints = await diarization.receivedSpeakerConstraints
        XCTAssertEqual(constraints, [.range(min: 1, max: 2)])
    }

    func testTranscribeMeetingWithoutAttendeeCountDiarizesUnconstrained() async throws {
        let recording = try makeDualSourceMeetingRecording(displayName: "Meeting Without Calendar")
        defer { try? FileManager.default.removeItem(at: recording.folderURL) }

        await mockSTT.configureSequence(results: meetingSourceSTTResults())

        let diarization = MockDiarizationService()
        let service = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            shouldDiarizeMeetings: { true },
            diarizationService: diarization
        )

        _ = try await service.transcribeMeeting(recording: recording)

        let constraints = await diarization.receivedSpeakerConstraints
        XCTAssertEqual(constraints, [nil])
    }

    func testTranscribeMeetingExplicitConstraintWinsOverOneAttendeePrior() async throws {
        let recordingFolder = URL(fileURLWithPath: AppPaths.tempDir)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: recordingFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: recordingFolder) }
        let recording = try makeDualSourceMeetingRecording(
            displayName: "One On One With CLI Count",
            folderURL: recordingFolder,
            calendarEventSnapshot: makeCalendarSnapshot(attendeeCount: 1)
        )

        await mockSTT.configureSequence(results: [
            STTResult(text: "local", words: [
                TimestampedWord(word: "local", startMs: 0, endMs: 200, confidence: 0.9),
            ]),
            STTResult(text: "one two", words: [
                TimestampedWord(word: "one", startMs: 0, endMs: 200, confidence: 0.9),
                TimestampedWord(word: "two", startMs: 300, endMs: 500, confidence: 0.9),
            ]),
        ])

        // `macparakeet-cli retranscribe --speaker-count 2` on an archived 1:1 meeting.
        let diarization = MockDiarizationService()
        await diarization.configureExplicitConstraint(.exact(2))
        await diarization.configure(result: MacParakeetDiarizationResult(
            segments: [
                SpeakerSegment(speakerId: "S1", startMs: 0, endMs: 200),
                SpeakerSegment(speakerId: "S2", startMs: 300, endMs: 500),
            ],
            speakerCount: 2,
            speakers: [
                SpeakerInfo(id: "S1", label: "Speaker 1"),
                SpeakerInfo(id: "S2", label: "Speaker 2"),
            ]
        ))
        let service = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            shouldDiarizeMeetings: { true },
            diarizationService: diarization
        )

        let result = try await service.transcribeMeeting(recording: recording)

        let diarizeCalled = await diarization.diarizeCalled
        XCTAssertTrue(diarizeCalled)
        let constraints = await diarization.receivedSpeakerConstraints
        XCTAssertEqual(constraints, [nil], "the service already holds the explicit constraint; no calendar hint is layered on")
        XCTAssertEqual(result.wordTimestamps?.map(\.speakerId), ["microphone", "system:S1", "system:S2"])
    }

    func testTranscribeMeetingExplicitRangeDropsAttendeeBoundsHint() async throws {
        let recordingFolder = URL(fileURLWithPath: AppPaths.tempDir)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: recordingFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: recordingFolder) }
        let recording = try makeDualSourceMeetingRecording(
            displayName: "Three Attendees With CLI Range",
            folderURL: recordingFolder,
            calendarEventSnapshot: makeCalendarSnapshot(attendeeCount: 3)
        )

        await mockSTT.configureSequence(results: meetingSourceSTTResults())

        let diarization = MockDiarizationService()
        await diarization.configureExplicitConstraint(.range(min: 1, max: 2))
        let service = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            shouldDiarizeMeetings: { true },
            diarizationService: diarization
        )

        _ = try await service.transcribeMeeting(recording: recording)

        let constraints = await diarization.receivedSpeakerConstraints
        XCTAssertEqual(constraints, [nil])
    }

    func testTranscribeMeetingDiarizesMicrophoneWithoutSystemSpeech() async throws {
        for hasSystemTrack in [false, true] {
            let recording =
                try hasSystemTrack
                ? makeDualSourceMeetingRecording(displayName: "In-person meeting")
                : makeOneSourceMeetingRecording(displayName: "In-person meeting")
            defer { try? FileManager.default.removeItem(at: recording.folderURL) }

            let microphone = STTResult(
                text: "Hello there. Welcome.",
                words: [
                    TimestampedWord(word: "Hello", startMs: 0, endMs: 240, confidence: 0.9),
                    TimestampedWord(word: "there.", startMs: 400, endMs: 480, confidence: 0.9),
                    TimestampedWord(word: "Welcome.", startMs: 700, endMs: 920, confidence: 0.9),
                ]
            )
            let silence = STTResult(text: "", words: [])
            await mockSTT.configureSequence(results: hasSystemTrack ? [microphone, silence] : [microphone])

            let diarization = MockDiarizationService()
            await diarization.configure(
                result: MacParakeetDiarizationResult(
                    segments: [
                        SpeakerSegment(speakerId: "S1", startMs: 0, endMs: 240),
                        SpeakerSegment(speakerId: "S2", startMs: 700, endMs: 920),
                    ],
                    speakerCount: 2,
                    speakers: [SpeakerInfo(id: "S1", label: "Speaker 1"), SpeakerInfo(id: "S2", label: "Speaker 2")]
                ))
            let configuredService = TranscriptionService(
                audioProcessor: mockAudio,
                sttTranscriber: mockSTT,
                transcriptionRepo: transcriptionRepo,
                shouldDiarizeMeetings: { true },
                diarizationService: diarization
            )

            let result = try await configuredService.transcribeMeeting(recording: recording)

            XCTAssertEqual(result.rawTranscript, microphone.text)
            XCTAssertEqual(result.speakerCount, 2)
            XCTAssertEqual(
                result.speakers,
                [
                    SpeakerInfo(id: "microphone", label: "Unattributed"),
                    SpeakerInfo(id: "microphone:S1", label: "Speaker 1"),
                    SpeakerInfo(id: "microphone:S2", label: "Speaker 2"),
                ])
            let speakerIDs = ["microphone:S1", "microphone", "microphone:S2"]
            XCTAssertEqual(result.wordTimestamps?.map(\.speakerId), speakerIDs.map(Optional.some))
            XCTAssertEqual(result.diarizationSegments?.map(\.speakerId), speakerIDs)
            XCTAssertEqual(result.transcriptSegments?.map(\.speakerLabel), ["Speaker 1", "Unattributed", "Speaker 2"])
            XCTAssertEqual(result.transcriptSegments?.map(\.text), ["Hello", "there.", "Welcome."])

            let displayed = SpeakerAttributionResolver.resolve(transcription: result)
            XCTAssertEqual(displayed.turns.map(\.speakerLabel), ["Speaker 1", "Unattributed", "Speaker 2"])
            XCTAssertEqual(displayed.words.map(\.speakerId), speakerIDs.map(Optional.some))
        }
    }

    func testTranscribeMeetingKeepsMeWhenOnlyOneMicrophoneClusterClaimsWords() async throws {
        let recording = try makeOneSourceMeetingRecording(displayName: "One person")
        defer { try? FileManager.default.removeItem(at: recording.folderURL) }
        await mockSTT.configure(
            result: STTResult(
                text: "Hello.",
                words: [TimestampedWord(word: "Hello.", startMs: 0, endMs: 240, confidence: 0.9)]
            ))
        let diarization = MockDiarizationService()
        await diarization.configure(
            result: MacParakeetDiarizationResult(
                segments: [
                    SpeakerSegment(speakerId: "S1", startMs: 0, endMs: 240),
                    SpeakerSegment(speakerId: "S2", startMs: 700, endMs: 920),
                ],
                speakerCount: 2,
                speakers: [SpeakerInfo(id: "S1", label: "Speaker 1"), SpeakerInfo(id: "S2", label: "Speaker 2")]
            ))
        let configuredService = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            shouldDiarizeMeetings: { true },
            diarizationService: diarization
        )

        let result = try await configuredService.transcribeMeeting(recording: recording)

        XCTAssertEqual(result.wordTimestamps?.map(\.speakerId), ["microphone"])
        XCTAssertEqual(result.speakers, [SpeakerInfo(id: "microphone", label: "Me")])
    }

    func testTranscribeMeetingSkipsMicrophoneDiarizationWhenDisabled() async throws {
        let recording = try makeOneSourceMeetingRecording(displayName: "Meeting speaker detection off")
        defer { try? FileManager.default.removeItem(at: recording.folderURL) }
        await mockSTT.configure(
            result: STTResult(
                text: "Hello.",
                words: [TimestampedWord(word: "Hello.", startMs: 0, endMs: 240, confidence: 0.9)]
            ))
        let diarization = MockDiarizationService()
        let service = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            shouldDiarize: { true },
            shouldDiarizeMeetings: { false },
            diarizationService: diarization
        )

        let result = try await service.transcribeMeeting(recording: recording)
        let diarizeCalled = await diarization.diarizeCalled

        XCTAssertFalse(diarizeCalled)
        XCTAssertEqual(result.speakerCount, 1)
        XCTAssertEqual(result.speakers, [SpeakerInfo(id: "microphone", label: "Me")])
        XCTAssertEqual(result.wordTimestamps?.map(\.speakerId), ["microphone"])
    }

    func testTranscribeMeetingUsesMeetingDiarizationPreference() async throws {
        let recording = try makeDualSourceMeetingRecording(displayName: "Meeting Diarization Off")
        defer { try? FileManager.default.removeItem(at: recording.folderURL) }

        await mockSTT.configureSequence(results: meetingSourceSTTResults())

        let diarization = MockDiarizationService()
        await diarization.configure(result: MacParakeetDiarizationResult(
            segments: [
                SpeakerSegment(speakerId: "S1", startMs: 0, endMs: 200),
            ],
            speakerCount: 1,
            speakers: [
                SpeakerInfo(id: "S1", label: "Speaker 1"),
            ]
        ))

        let service = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            shouldDiarize: { true },
            shouldDiarizeMeetings: { false },
            diarizationService: diarization
        )

        let result = try await service.transcribeMeeting(recording: recording)
        let diarizeCalled = await diarization.diarizeCalled

        XCTAssertFalse(diarizeCalled)
        XCTAssertEqual(result.speakerCount, 2)
        XCTAssertEqual(result.speakers, [
            SpeakerInfo(id: "microphone", label: "Me"),
            SpeakerInfo(id: "system", label: "Others"),
        ])
        XCTAssertEqual(result.wordTimestamps?.map(\.speakerId), ["microphone", "system"])
    }

    func testTranscribeMeetingPreservesOverlappingMicrophoneAndSystemSpeech() async throws {
        let recordingFolder = URL(fileURLWithPath: AppPaths.tempDir)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: recordingFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: recordingFolder) }

        let mixedURL = recordingFolder.appendingPathComponent("meeting-playback.m4a")
        let microphoneURL = recordingFolder.appendingPathComponent("microphone-raw.m4a")
        let systemURL = recordingFolder.appendingPathComponent("system-raw.m4a")
        XCTAssertTrue(FileManager.default.createFile(atPath: mixedURL.path, contents: Data("mixed".utf8)))
        XCTAssertTrue(FileManager.default.createFile(atPath: microphoneURL.path, contents: Data("microphone".utf8)))
        XCTAssertTrue(FileManager.default.createFile(atPath: systemURL.path, contents: Data("system".utf8)))

        // Distinct overlapping speech must survive. Exact simultaneous phrases
        // of three or more words are instead subject to system-echo reconciliation.
        await mockSTT.configureSequence(results: [
            STTResult(
                text: "Yes I can now",
                words: [
                    TimestampedWord(word: "Yes", startMs: 120, endMs: 220, confidence: 0.9),
                    TimestampedWord(word: "I", startMs: 240, endMs: 320, confidence: 0.9),
                    TimestampedWord(word: "can", startMs: 340, endMs: 450, confidence: 0.9),
                    TimestampedWord(word: "now", startMs: 470, endMs: 540, confidence: 0.9),
                ]
            ),
            STTResult(
                text: "Can you hear me",
                words: [
                    TimestampedWord(word: "Can", startMs: 0, endMs: 100, confidence: 0.9),
                    TimestampedWord(word: "you", startMs: 120, endMs: 200, confidence: 0.9),
                    TimestampedWord(word: "hear", startMs: 220, endMs: 330, confidence: 0.9),
                    TimestampedWord(word: "me", startMs: 350, endMs: 420, confidence: 0.9),
                ]
            ),
        ])

        let recording = MeetingRecordingOutput(
            sessionID: UUID(),
            displayName: "Meeting Demo",
            folderURL: recordingFolder,
            mixedAudioURL: mixedURL,
            microphoneAudioURL: microphoneURL,
            systemAudioURL: systemURL,
            durationSeconds: 1.5,
            sourceAlignment: MeetingSourceAlignment(
                meetingOriginHostTime: nil,
                microphone: .init(firstHostTime: nil, lastHostTime: nil, startOffsetMs: 0, writtenFrameCount: 24_000, sampleRate: 48_000),
                system: .init(firstHostTime: nil, lastHostTime: nil, startOffsetMs: 0, writtenFrameCount: 24_000, sampleRate: 48_000)
            )
        )

        let result = try await service.transcribeMeeting(recording: recording)

        XCTAssertEqual(result.rawTranscript, "Can Yes you hear I can me now")
        XCTAssertEqual(result.wordTimestamps?.map(\.speakerId), [
            "system", "microphone", "system", "system", "microphone", "microphone", "system", "microphone",
        ])
        XCTAssertEqual(result.speakers, [
            SpeakerInfo(id: "microphone", label: "Me"),
            SpeakerInfo(id: "system", label: "Others"),
        ])
    }

    func testTranscribeMeetingLabelsUncoveredSystemWordsUnattributed() async throws {
        let recordingFolder = URL(fileURLWithPath: AppPaths.tempDir)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: recordingFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: recordingFolder) }

        let mixedURL = recordingFolder.appendingPathComponent("meeting-playback.m4a")
        let systemURL = recordingFolder.appendingPathComponent("system-raw.m4a")
        XCTAssertTrue(FileManager.default.createFile(atPath: mixedURL.path, contents: Data("mixed".utf8)))
        XCTAssertTrue(FileManager.default.createFile(atPath: systemURL.path, contents: Data("system".utf8)))

        await mockSTT.configureSequence(results: [
            STTResult(
                text: "Hello there",
                words: [
                    TimestampedWord(word: "Hello", startMs: 0, endMs: 180, confidence: 0.9),
                    TimestampedWord(word: "there", startMs: 200, endMs: 360, confidence: 0.9),
                ]
            ),
        ])

        let diarization = MockDiarizationService()
        await diarization.configure(result: MacParakeetDiarizationResult(
            segments: [
                SpeakerSegment(speakerId: "S1", startMs: 0, endMs: 180),
            ],
            speakerCount: 1,
            speakers: [
                SpeakerInfo(id: "S1", label: "Speaker 1"),
            ]
        ))

        let service = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            shouldDiarize: { true },
            diarizationService: diarization
        )

        let recording = MeetingRecordingOutput(
            sessionID: UUID(),
            displayName: "Meeting Demo",
            folderURL: recordingFolder,
            mixedAudioURL: mixedURL,
            microphoneAudioURL: recordingFolder.appendingPathComponent("microphone-raw.m4a"),
            systemAudioURL: systemURL,
            durationSeconds: 1.0,
            sourceAlignment: MeetingSourceAlignment(
                meetingOriginHostTime: nil,
                microphone: nil,
                system: .init(firstHostTime: nil, lastHostTime: nil, startOffsetMs: 0, writtenFrameCount: 24_000, sampleRate: 48_000)
            )
        )

        let result = try await service.transcribeMeeting(recording: recording)

        XCTAssertEqual(result.wordTimestamps?.map(\.speakerId), ["system:S1", "system"])
        XCTAssertEqual(result.speakers, [
            SpeakerInfo(id: "system", label: "Unattributed"),
            SpeakerInfo(id: "system:S1", label: "Others 1"),
        ])
        // The unattributed bucket is not a detected speaker (#1228).
        XCTAssertEqual(result.speakerCount, 1)
    }

    func testTranscribeMeetingPreservesSingleSourceModelText() async throws {
        let recordingFolder = URL(fileURLWithPath: AppPaths.tempDir)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: recordingFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: recordingFolder) }

        let mixedURL = recordingFolder.appendingPathComponent("meeting-playback.m4a")
        let microphoneURL = recordingFolder.appendingPathComponent("microphone-raw.m4a")
        XCTAssertTrue(FileManager.default.createFile(atPath: mixedURL.path, contents: Data("mixed".utf8)))
        XCTAssertTrue(FileManager.default.createFile(atPath: microphoneURL.path, contents: Data("microphone".utf8)))

        await mockSTT.configureSequence(results: [
            STTResult(
                text: "Hello, there.",
                words: [
                    TimestampedWord(word: "Hello", startMs: 0, endMs: 180, confidence: 0.9),
                    TimestampedWord(word: "there", startMs: 220, endMs: 420, confidence: 0.9),
                ]
            ),
        ])

        let recording = MeetingRecordingOutput(
            sessionID: UUID(),
            displayName: "Meeting Demo",
            folderURL: recordingFolder,
            mixedAudioURL: mixedURL,
            microphoneAudioURL: microphoneURL,
            systemAudioURL: recordingFolder.appendingPathComponent("system-raw.m4a"),
            durationSeconds: 1.0,
            sourceAlignment: MeetingSourceAlignment(
                meetingOriginHostTime: nil,
                microphone: .init(firstHostTime: nil, lastHostTime: nil, startOffsetMs: 0, writtenFrameCount: 24_000, sampleRate: 48_000),
                system: nil
            )
        )

        let result = try await service.transcribeMeeting(recording: recording)

        XCTAssertEqual(result.rawTranscript, "Hello, there.")
        XCTAssertEqual(result.wordTimestamps?.map(\.speakerId), ["microphone", "microphone"])
    }

    func testTranscribeMeetingPreservesSingleSourceModelTextWithoutWordTimestamps() async throws {
        let recordingFolder = URL(fileURLWithPath: AppPaths.tempDir)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: recordingFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: recordingFolder) }

        let mixedURL = recordingFolder.appendingPathComponent("meeting-playback.m4a")
        let microphoneURL = recordingFolder.appendingPathComponent("microphone-raw.m4a")
        XCTAssertTrue(FileManager.default.createFile(atPath: mixedURL.path, contents: Data("mixed".utf8)))
        XCTAssertTrue(FileManager.default.createFile(atPath: microphoneURL.path, contents: Data("microphone".utf8)))

        await mockSTT.configureSequence(results: [
            STTResult(
                text: "Hello, there.",
                words: []
            ),
        ])

        let recording = MeetingRecordingOutput(
            sessionID: UUID(),
            displayName: "Meeting Demo",
            folderURL: recordingFolder,
            mixedAudioURL: mixedURL,
            microphoneAudioURL: microphoneURL,
            systemAudioURL: recordingFolder.appendingPathComponent("system-raw.m4a"),
            durationSeconds: 1.0,
            sourceAlignment: MeetingSourceAlignment(
                meetingOriginHostTime: nil,
                microphone: .init(firstHostTime: nil, lastHostTime: nil, startOffsetMs: 0, writtenFrameCount: 24_000, sampleRate: 48_000),
                system: nil
            )
        )

        let result = try await service.transcribeMeeting(recording: recording)

        XCTAssertEqual(result.rawTranscript, "Hello, there.")
        XCTAssertEqual(result.wordTimestamps, [])
        XCTAssertNil(result.transcriptSegments)
    }

    func testTranscribeMeetingPreservesContiguousDualSourceModelText() async throws {
        let recordingFolder = URL(fileURLWithPath: AppPaths.tempDir)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: recordingFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: recordingFolder) }

        let mixedURL = recordingFolder.appendingPathComponent("meeting-playback.m4a")
        let microphoneURL = recordingFolder.appendingPathComponent("microphone-raw.m4a")
        let systemURL = recordingFolder.appendingPathComponent("system-raw.m4a")
        XCTAssertTrue(FileManager.default.createFile(atPath: mixedURL.path, contents: Data("mixed".utf8)))
        XCTAssertTrue(FileManager.default.createFile(atPath: microphoneURL.path, contents: Data("microphone".utf8)))
        XCTAssertTrue(FileManager.default.createFile(atPath: systemURL.path, contents: Data("system".utf8)))

        await mockSTT.configureSequence(results: [
            STTResult(
                text: "Hello, there.",
                words: [
                    TimestampedWord(word: "hello", startMs: 0, endMs: 180, confidence: 0.9),
                    TimestampedWord(word: "there", startMs: 220, endMs: 420, confidence: 0.9),
                ]
            ),
            STTResult(
                text: "Sounds good.",
                words: [
                    TimestampedWord(word: "sounds", startMs: 20, endMs: 280, confidence: 0.9),
                    TimestampedWord(word: "good", startMs: 320, endMs: 560, confidence: 0.9),
                ]
            ),
        ])

        let recording = MeetingRecordingOutput(
            sessionID: UUID(),
            displayName: "Meeting Demo",
            folderURL: recordingFolder,
            mixedAudioURL: mixedURL,
            microphoneAudioURL: microphoneURL,
            systemAudioURL: systemURL,
            durationSeconds: 1.5,
            sourceAlignment: MeetingSourceAlignment(
                meetingOriginHostTime: nil,
                microphone: .init(firstHostTime: nil, lastHostTime: nil, startOffsetMs: 0, writtenFrameCount: 24_000, sampleRate: 48_000),
                system: .init(firstHostTime: nil, lastHostTime: nil, startOffsetMs: 900, writtenFrameCount: 24_000, sampleRate: 48_000)
            )
        )

        let result = try await service.transcribeMeeting(recording: recording)

        XCTAssertEqual(result.rawTranscript, "Hello, there. Sounds good.")
    }

    func testTranscribeMeetingPreservesContiguousSourceTextWhenOneSourceHasNoWordTimestamps() async throws {
        let recordingFolder = URL(fileURLWithPath: AppPaths.tempDir)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: recordingFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: recordingFolder) }

        let mixedURL = recordingFolder.appendingPathComponent("meeting-playback.m4a")
        let microphoneURL = recordingFolder.appendingPathComponent("microphone-raw.m4a")
        let systemURL = recordingFolder.appendingPathComponent("system-raw.m4a")
        XCTAssertTrue(FileManager.default.createFile(atPath: mixedURL.path, contents: Data("mixed".utf8)))
        XCTAssertTrue(FileManager.default.createFile(atPath: microphoneURL.path, contents: Data("microphone".utf8)))
        XCTAssertTrue(FileManager.default.createFile(atPath: systemURL.path, contents: Data("system".utf8)))

        await mockSTT.configureSequence(results: [
            STTResult(
                text: "Hello, there.",
                words: []
            ),
            STTResult(
                text: "Sounds good.",
                words: [
                    TimestampedWord(word: "sounds", startMs: 20, endMs: 280, confidence: 0.9),
                    TimestampedWord(word: "good", startMs: 320, endMs: 560, confidence: 0.9),
                ]
            ),
        ])

        let recording = MeetingRecordingOutput(
            sessionID: UUID(),
            displayName: "Meeting Demo",
            folderURL: recordingFolder,
            mixedAudioURL: mixedURL,
            microphoneAudioURL: microphoneURL,
            systemAudioURL: systemURL,
            durationSeconds: 1.5,
            sourceAlignment: MeetingSourceAlignment(
                meetingOriginHostTime: nil,
                microphone: .init(firstHostTime: nil, lastHostTime: nil, startOffsetMs: 0, writtenFrameCount: 24_000, sampleRate: 48_000),
                system: .init(firstHostTime: nil, lastHostTime: nil, startOffsetMs: 900, writtenFrameCount: 24_000, sampleRate: 48_000)
            )
        )

        let result = try await service.transcribeMeeting(recording: recording)

        XCTAssertEqual(result.rawTranscript, "Hello, there. Sounds good.")
        XCTAssertEqual(result.wordTimestamps?.map(\.speakerId), ["system", "system"])
    }

    func testTranscribeMeetingSttFailureEmitsSttStageTelemetry() async throws {
        let telemetry = TelemetrySpy()
        Telemetry.configure(telemetry)
        defer { Telemetry.configure(NoOpTelemetryService()) }

        let recordingFolder = URL(fileURLWithPath: AppPaths.tempDir)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: recordingFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: recordingFolder) }

        let mixedURL = recordingFolder.appendingPathComponent("meeting-playback.m4a")
        let microphoneURL = recordingFolder.appendingPathComponent("microphone-raw.m4a")
        XCTAssertTrue(FileManager.default.createFile(atPath: mixedURL.path, contents: Data("mixed".utf8)))
        XCTAssertTrue(FileManager.default.createFile(atPath: microphoneURL.path, contents: Data("microphone".utf8)))

        await mockSTT.configure(error: STTError.transcriptionFailed("Model error"))

        let recording = MeetingRecordingOutput(
            sessionID: UUID(),
            displayName: "Meeting Demo",
            folderURL: recordingFolder,
            mixedAudioURL: mixedURL,
            microphoneAudioURL: microphoneURL,
            systemAudioURL: recordingFolder.appendingPathComponent("system-raw.m4a"),
            durationSeconds: 1.0,
            sourceAlignment: MeetingSourceAlignment(
                meetingOriginHostTime: nil,
                microphone: .init(firstHostTime: nil, lastHostTime: nil, startOffsetMs: 0, writtenFrameCount: 24_000, sampleRate: 48_000),
                system: nil
            )
        )

        do {
            _ = try await service.transcribeMeeting(recording: recording)
            XCTFail("Should have thrown")
        } catch let error as STTError {
            guard case .transcriptionFailed = error else {
                return XCTFail("Unexpected STT error: \(error)")
            }
        }

        let events = telemetry.snapshot()
        let failedEvent = events.reversed().first {
            if case .transcriptionFailed = $0 { return true }
            return false
        }
        guard case .transcriptionFailed(let source, let stage, let errorType, _) = try XCTUnwrap(failedEvent) else {
            return XCTFail("Expected transcription_failed telemetry")
        }
        XCTAssertEqual(source, .meeting)
        XCTAssertEqual(stage, .stt)
        XCTAssertEqual(errorType, "STTError.transcriptionFailed")
    }

    func testMeetingSourceRetranscribeUsesBatchLane() async throws {
        let expectedResult = STTResult(text: "Meeting archive retranscribe")
        await mockSTT.configure(result: expectedResult)

        let fileURL = URL(fileURLWithPath: "/tmp/meeting-archive.m4a")
        _ = try await service.transcribe(fileURL: fileURL, source: .meeting)

        let lastJob = await mockSTT.lastJob
        XCTAssertEqual(lastJob, .fileTranscription)
    }

    func testRetranscribeExistingFileUpdatesOriginalRowWithoutDuplicate() async throws {
        var original = Transcription(
            id: UUID(),
            createdAt: Date(timeIntervalSince1970: 123),
            fileName: "lecture.mp3",
            filePath: "/tmp/lecture.mp3",
            audioTrackOrdinal: 1,
            rawTranscript: "Old transcript",
            cleanTranscript: "Edited old transcript",
            wordTimestamps: [
                WordTimestamp(word: "Old", startMs: 0, endMs: 100, confidence: 0.9, speakerId: "S1")
            ],
            speakerCount: 1,
            speakers: [SpeakerInfo(id: "S1", label: "Speaker 1")],
            diarizationSegments: [DiarizationSegmentRecord(speakerId: "S1", startMs: 0, endMs: 100)],
            status: .completed,
            sourceURL: "https://youtube.com/watch?v=abc123",
            thumbnailURL: "https://img.youtube.com/vi/abc123/default.jpg",
            channelName: "Channel",
            videoDescription: "Description",
            isFavorite: true,
            sourceType: .youtube
        )
        original.durationMs = 30_000
        try transcriptionRepo.save(original)
        await mockSTT.configure(result: STTResult(
            text: "New transcript",
            words: [
                TimestampedWord(word: "New", startMs: 0, endMs: 120, confidence: 0.98),
                TimestampedWord(word: "transcript", startMs: 150, endMs: 420, confidence: 0.97),
            ]
        ))

        let result = try await service.retranscribe(
            existing: original,
            fileURL: URL(fileURLWithPath: "/tmp/lecture.mp3"),
            source: .youtube,
            onProgress: nil
        )

        let all = try transcriptionRepo.fetchAll(limit: nil)
        XCTAssertEqual(all.count, 1)
        XCTAssertEqual(result.id, original.id)
        XCTAssertEqual(all[0].id, original.id)
        XCTAssertEqual(all[0].rawTranscript, "New transcript")
        XCTAssertNil(all[0].cleanTranscript)
        XCTAssertEqual(all[0].wordTimestamps?.map(\.word), ["New", "transcript"])
        XCTAssertNil(all[0].speakerCount)
        XCTAssertNil(all[0].speakers)
        XCTAssertNil(all[0].diarizationSegments)
        XCTAssertEqual(all[0].createdAt, original.createdAt)
        XCTAssertEqual(all[0].fileName, original.fileName)
        XCTAssertEqual(all[0].filePath, original.filePath)
        XCTAssertEqual(all[0].sourceURL, original.sourceURL)
        XCTAssertEqual(all[0].thumbnailURL, original.thumbnailURL)
        XCTAssertEqual(all[0].channelName, original.channelName)
        XCTAssertEqual(all[0].videoDescription, original.videoDescription)
        XCTAssertEqual(all[0].isFavorite, true)
        XCTAssertEqual(all[0].sourceType, .youtube)
        XCTAssertEqual(all[0].audioTrackOrdinal, 1)
        let convertedAudioTrackOrdinal = await mockAudio.lastAudioTrackOrdinal
        XCTAssertEqual(convertedAudioTrackOrdinal, 1)
        XCTAssertEqual(all[0].status, .completed)
        XCTAssertEqual(result.durationMs, 420, "Ordinary file retranscription keeps its existing duration policy")
        XCTAssertEqual(all[0].durationMs, 420)
        XCTAssertEqual(all[0].transcriptSegments?.map(\.text), ["New transcript"])
        let indexedText: [String] = try segmentRepo.fetch(transcriptionId: original.id).map(\.text)
        XCTAssertEqual(indexedText, ["New transcript"])
    }

    func testCancelledFileRetranscriptionDiscardsLateDiarizationSuccess() async throws {
        try await assertRetranscriptionCancellationBoundary(source: .file, stage: .diarization, fails: false)
    }

    func testCancelledFileRetranscriptionDiscardsLateDiarizationError() async throws {
        try await assertRetranscriptionCancellationBoundary(source: .file, stage: .diarization, fails: true)
    }

    func testCancelledMeetingRetranscriptionDiscardsLateDiarizationSuccess() async throws {
        try await assertRetranscriptionCancellationBoundary(source: .meeting, stage: .diarization, fails: false)
    }

    func testCancelledMeetingRetranscriptionDiscardsLateDiarizationError() async throws {
        try await assertRetranscriptionCancellationBoundary(source: .meeting, stage: .diarization, fails: true)
    }

    func testFileRetranscriptionRetainsASRWhenOptionalDiarizationFails() async throws {
        try await assertRetranscriptionCancellationBoundary(
            source: .file, stage: .diarization, fails: true, cancel: false)
    }

    func testMeetingRetranscriptionRetainsASRWhenOptionalDiarizationFails() async throws {
        try await assertRetranscriptionCancellationBoundary(
            source: .meeting, stage: .diarization, fails: true, cancel: false)
    }

    func testCancelledFileRetranscriptionDiscardsLateFormatterSuccess() async throws {
        try await assertRetranscriptionCancellationBoundary(source: .file, stage: .formatter, fails: false)
    }

    func testCancelledFileRetranscriptionDiscardsLateFormatterError() async throws {
        try await assertRetranscriptionCancellationBoundary(source: .file, stage: .formatter, fails: true)
    }

    func testCancelledMeetingRetranscriptionDiscardsLateFormatterSuccess() async throws {
        try await assertRetranscriptionCancellationBoundary(source: .meeting, stage: .formatter, fails: false)
    }

    func testCancelledMeetingRetranscriptionDiscardsLateFormatterError() async throws {
        try await assertRetranscriptionCancellationBoundary(source: .meeting, stage: .formatter, fails: true)
    }

    func testCancelledMeetingRetranscriptionDiscardsLateTitleSuccess() async throws {
        try await assertRetranscriptionCancellationBoundary(source: .meeting, stage: .title, fails: false)
    }

    func testCancelledMeetingRetranscriptionDiscardsLateTitleError() async throws {
        try await assertRetranscriptionCancellationBoundary(source: .meeting, stage: .title, fails: true)
    }

    private enum CancellationBoundaryStage: Sendable {
        case diarization
        case formatter
        case title
    }

    private func assertRetranscriptionCancellationBoundary(
        source: TelemetryTranscriptionSource,
        stage: CancellationBoundaryStage,
        fails: Bool,
        cancel: Bool = true,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let recording = source == .meeting ? try makeDualSourceMeetingRecording(displayName: "Meeting") : nil
        defer {
            if let recording { try? FileManager.default.removeItem(at: recording.folderURL) }
        }
        var original = Transcription(
            createdAt: Date(timeIntervalSince1970: 123),
            fileName: "Meeting", filePath: recording?.mixedAudioURL.path ?? "/tmp/cancellation-fixture.wav",
            durationMs: 2_000,
            rawTranscript: "Original searchable transcript", cleanTranscript: "Original edited transcript",
            wordTimestamps: [
                WordTimestamp(word: "Original searchable transcript", startMs: 0, endMs: 1_000, confidence: 1)
            ],
            status: .completed, isFavorite: true, sourceType: source == .meeting ? .meeting : .file,
            isTranscriptEdited: true, userNotes: "User notes remain intact",
            engine: "whisper", derivedTitle: "Original title", derivedSnippet: "Original snippet",
            updatedAt: Date(timeIntervalSince1970: 456)
        )
        original.transcriptSegments = KnowledgeSegmenter.materializeFileTranscriptSegments(
            words: try XCTUnwrap(original.wordTimestamps), speakers: nil
        )
        try transcriptionRepo.save(original)
        try segmentRepo.replaceSegments(for: original)
        // Compare the database's own round-tripped record to avoid date encoding
        // precision differences and cover metadata beyond the text assertions.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let before = try encoder.encode(XCTUnwrap(transcriptionRepo.fetch(id: original.id)))
        let segmentsBefore = try segmentRepo.fetch(transcriptionId: original.id)
        XCTAssertFalse(segmentsBefore.isEmpty, file: file, line: line)
        XCTAssertEqual(try segmentRepo.search(SegmentSearchQuery(query: "Original")).count, 1, file: file, line: line)

        let replacementText =
            "We reviewed the product roadmap launch plan customer onboarding risks and next milestones for the mobile beta release"
        let sttResult = STTResult(text: replacementText, words: timestampedWords(from: replacementText))
        await mockSTT.configureSequence(results: recording == nil ? [sttResult] : [sttResult, sttResult])
        let started = expectation(description: "Non-cooperative backend started")
        let release = TestAsyncSignal()
        // Even a failed assertion/setup after starting cannot strand a worker.
        defer { Task { await release.signal() } }
        let diarizer = GatedTranscriptionDiarizer(started: started, release: release, fails: fails)
        let formatter = MockLLMService()
        formatter.formatTranscriptResult = "Late formatted replacement"
        if fails { formatter.errorToThrow = LLMError.providerError("Late test formatter error") }
        formatter.formatTranscriptHook = {
            started.fulfill()
            await release.wait()
        }
        let llm: any LLMServiceProtocol =
            stage == .title
            ? GatedTranscriptionTitleService(started: started, release: release, fails: fails)
            : formatter
        let telemetry = TelemetrySpy()
        Telemetry.configure(telemetry)
        defer { Telemetry.configure(NoOpTelemetryService()) }
        let service = TranscriptionService(
            audioProcessor: mockAudio, sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo, segmentRepo: segmentRepo,
            processingMode: { .raw }, llmService: llm, llmRunRepo: llmRunRepo,
            shouldUseAIFormatter: { stage == .formatter },
            shouldAutoGenerateMeetingTitles: { stage == .title },
            shouldDiarize: { stage == .diarization }, shouldDiarizeMeetings: { stage == .diarization },
            diarizationService: diarizer,
            meetingArtifactStore: nil, meetingAutomationHookRunner: nil
        )
        let savedOriginal = original
        let task = Task {
            if let recording {
                return try await service.retranscribeMeeting(existing: savedOriginal, recording: recording)
            }
            return try await service.retranscribe(
                existing: savedOriginal, fileURL: URL(fileURLWithPath: savedOriginal.filePath!), source: source
            )
        }
        await fulfillment(of: [started], timeout: 2)
        if cancel { task.cancel() }
        await release.signal()
        if cancel {
            do {
                _ = try await task.value
                XCTFail("A cancelled replacement must not return success", file: file, line: line)
            } catch {
                XCTAssertTrue(error is CancellationError, "Unexpected error: \(error)", file: file, line: line)
            }
            let persisted = try XCTUnwrap(transcriptionRepo.fetch(id: original.id))
            XCTAssertEqual(persisted.rawTranscript, original.rawTranscript, file: file, line: line)
            XCTAssertEqual(persisted.cleanTranscript, original.cleanTranscript, file: file, line: line)
            XCTAssertEqual(
                try encoder.encode(persisted), before, "All prior text and metadata must remain intact", file: file,
                line: line)
            XCTAssertEqual(try segmentRepo.fetch(transcriptionId: original.id), segmentsBefore, file: file, line: line)
            XCTAssertEqual(
                try segmentRepo.search(SegmentSearchQuery(query: "Original")).count, 1, file: file, line: line)
            XCTAssertTrue(try segmentRepo.search(SegmentSearchQuery(query: "roadmap")).isEmpty, file: file, line: line)
            XCTAssertTrue(try llmRunRepo.fetchForTranscription(id: original.id).isEmpty, file: file, line: line)
            XCTAssertTrue(
                telemetry.snapshot().contains {
                    if case .transcriptionCancelled = $0 { return true }
                    return false
                }, file: file, line: line)
            XCTAssertFalse(
                telemetry.snapshot().contains {
                    if case .transcriptionCompleted = $0 { return true }
                    if stage == .diarization {
                        if case .diarizationCompleted = $0 { return true }
                        if case .diarizationFailed = $0 { return true }
                    }
                    return false
                }, file: file, line: line)
        } else {
            let result = try await task.value
            XCTAssertEqual(result.status, .completed, file: file, line: line)
            XCTAssertTrue(result.rawTranscript?.contains("roadmap") == true, file: file, line: line)
            XCTAssertEqual(
                try transcriptionRepo.fetch(id: original.id)?.rawTranscript, result.rawTranscript, file: file,
                line: line)
            XCTAssertFalse(try segmentRepo.search(SegmentSearchQuery(query: "roadmap")).isEmpty, file: file, line: line)
            XCTAssertTrue(
                telemetry.snapshot().contains {
                    if case .diarizationFailed = $0 { return true }
                    return false
                }, file: file, line: line)
        }
    }

    func testRetranscribeDeletedDuringSTTDoesNotReturnOrRecreateRecording() async throws {
        let original = Transcription(
            fileName: "Deleted meeting", filePath: "/tmp/meeting.wav",
            rawTranscript: "Old transcript", status: .completed, sourceType: .meeting
        )
        try transcriptionRepo.save(original)
        let started = expectation(description: "STT suspended")
        let (release, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        await mockSTT.configure(result: STTResult(text: "New transcript"))
        await mockSTT.setTranscribeHook {
            started.fulfill()
            for await _ in release { break }
        }
        let service = try XCTUnwrap(service)
        let task = Task {
            try await service.retranscribe(
                existing: original, fileURL: URL(fileURLWithPath: "/tmp/meeting.wav"), source: .meeting
            )
        }
        await fulfillment(of: [started], timeout: 2)
        XCTAssertTrue(try transcriptionRepo.delete(id: original.id))
        continuation.yield(())
        do {
            _ = try await task.value
            XCTFail("Deleted recording must not be returned as a successful completion")
        } catch {
            XCTAssertEqual(error as? TranscriptionCompletionError, .recordingDeleted)
        }
        XCTAssertNil(try transcriptionRepo.fetch(id: original.id))
        XCTAssertTrue(try segmentRepo.fetch(transcriptionId: original.id).isEmpty)
    }

    func testRetranscribePreservesMetadataEditedWhileSTTIsSuspended() async throws {
        let original = Transcription(
            fileName: "Original meeting", filePath: "/tmp/meeting.wav",
            rawTranscript: "Old transcript", status: .completed,
            sourceType: .meeting, userNotes: "Old notes"
        )
        try transcriptionRepo.save(original)
        let type = MeetingType(name: "Customer")
        try MeetingTypeRepository(dbQueue: dbManager.dbQueue).save(type)
        let started = expectation(description: "STT suspended")
        let (release, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        await mockSTT.configure(result: STTResult(text: "New transcript"))
        await mockSTT.setTranscribeHook {
            started.fulfill()
            for await _ in release { break }
        }
        let service = try XCTUnwrap(service)
        let task = Task {
            try await service.retranscribe(
                existing: original, fileURL: URL(fileURLWithPath: "/tmp/meeting.wav"), source: .meeting
            )
        }
        await fulfillment(of: [started], timeout: 2)
        try transcriptionRepo.updateUserNotes(id: original.id, userNotes: "Notes saved during STT")
        try transcriptionRepo.updateMeetingType(id: original.id, meetingTypeId: type.id)
        _ = try transcriptionRepo.updateFileName(id: original.id, fileName: "Renamed during STT")
        try transcriptionRepo.updateFavorite(id: original.id, isFavorite: true)
        continuation.yield(())
        let result = try await task.value
        let persisted = try XCTUnwrap(transcriptionRepo.fetch(id: original.id))
        for snapshot in [result, persisted] {
            XCTAssertEqual(snapshot.userNotes, "Notes saved during STT")
            XCTAssertEqual(snapshot.meetingTypeId, type.id)
            XCTAssertEqual(snapshot.fileName, "Renamed during STT")
            XCTAssertEqual(snapshot.derivedTitle, "Renamed during STT")
            XCTAssertTrue(snapshot.isFavorite)
            XCTAssertEqual(snapshot.rawTranscript, "New transcript")
        }
    }

    func testRetranscribeExactSpeakerCountUsesFreshConstrainedServiceAndForcesDiarization() async throws {
        let original = Transcription(
            id: UUID(),
            fileName: "interview.wav",
            filePath: "/tmp/interview.wav",
            rawTranscript: "Old",
            status: .completed,
            sourceType: .file
        )
        try transcriptionRepo.save(original)
        await mockSTT.configure(result: STTResult(
            text: "Fresh words",
            words: [TimestampedWord(word: "Fresh", startMs: 0, endMs: 200, confidence: 1)]
        ))
        let diarization = MockDiarizationService()
        await diarization.configure(result: MacParakeetDiarizationResult(
            segments: [SpeakerSegment(speakerId: "S1", startMs: 0, endMs: 200)],
            speakerCount: 1,
            speakers: [SpeakerInfo(id: "S1", label: "Speaker 1")]
        ))
        let recorder = DiarizationConstraintRecorder()
        let configuredService = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            shouldDiarize: { false },
            diarizationService: nil,
            diarizationServiceFactory: DiarizationServiceFactory { constraint in
                recorder.record(constraint)
                return diarization
            }
        )

        let result = try await configuredService.retranscribe(
            existing: original,
            fileURL: URL(fileURLWithPath: "/tmp/interview.wav"),
            source: .file,
            speechEngineOverride: nil,
            speakerSelection: .exact(3)
        )

        XCTAssertEqual(recorder.constraints, [.exact(3)])
        let exactDiarizeCalled = await diarization.diarizeCalled
        XCTAssertTrue(exactDiarizeCalled)
        XCTAssertEqual(result.speakers, [SpeakerInfo(id: "S1", label: "Speaker 1")])
    }

    func testFirstRunFileExactSpeakerCountUsesConstrainedServiceAndPersists() async throws {
        await mockSTT.configure(result: STTResult(
            text: "Hello there",
            words: [TimestampedWord(word: "Hello", startMs: 0, endMs: 200, confidence: 1)]
        ))
        let diarization = MockDiarizationService()
        await diarization.configure(result: MacParakeetDiarizationResult(
            segments: [SpeakerSegment(speakerId: "S1", startMs: 0, endMs: 200)],
            speakerCount: 1,
            speakers: [SpeakerInfo(id: "S1", label: "Speaker 1")]
        ))
        let recorder = DiarizationConstraintRecorder()
        let configuredService = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            diarizationService: nil,
            diarizationServiceFactory: DiarizationServiceFactory { constraint in
                recorder.record(constraint)
                return diarization
            }
        )

        let result = try await configuredService.transcribe(
            fileURL: URL(fileURLWithPath: "/tmp/podcast.wav"),
            audioTrackOrdinal: nil,
            speakerSelection: .exact(2)
        )

        XCTAssertEqual(recorder.constraints, [.exact(2)])
        let diarizeCalled = await diarization.diarizeCalled
        XCTAssertTrue(diarizeCalled)
        let persisted = try XCTUnwrap(transcriptionRepo.fetch(id: result.id))
        XCTAssertEqual(persisted.status, .completed)
        XCTAssertEqual(persisted.speakers, [SpeakerInfo(id: "S1", label: "Speaker 1")])
    }

    func testFirstRunURLExactSpeakerCountUsesConstrainedService() async throws {
        let thumbnailDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("url-speaker-count-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: thumbnailDir) }
        let downloadedURL = try makeTempDownloadedAudio()
        defer { try? FileManager.default.removeItem(at: downloadedURL) }
        let downloader = MockYouTubeDownloader(result: YouTubeDownloader.DownloadResult(
            audioFileURL: downloadedURL,
            title: "Interview",
            durationSeconds: 60
        ))
        await mockSTT.configure(result: STTResult(
            text: "Hello there",
            words: [TimestampedWord(word: "Hello", startMs: 0, endMs: 200, confidence: 1)]
        ))
        let diarization = MockDiarizationService()
        let recorder = DiarizationConstraintRecorder()
        let configuredService = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            youtubeDownloader: downloader,
            diarizationService: nil,
            diarizationServiceFactory: DiarizationServiceFactory { constraint in
                recorder.record(constraint)
                return diarization
            },
            mediaMetadataExtractor: StubMediaMetadataExtractor(metadata: .empty),
            thumbnailCache: ThumbnailCacheService(cacheDir: thumbnailDir.path)
        )

        _ = try await configuredService.transcribeURL(
            urlString: "https://youtu.be/dQw4w9WgXcQ",
            speakerSelection: .exact(3)
        )

        XCTAssertEqual(recorder.constraints, [.exact(3)])
        let diarizeCalled = await diarization.diarizeCalled
        XCTAssertTrue(diarizeCalled)
    }

    func testFirstRunApplePodcastsExactSpeakerCountUsesConstrainedServiceAndPersists() async throws {
        let downloadedURL = try makeTempDownloadedAudio(fileExtension: "mp3")
        defer { try? FileManager.default.removeItem(at: downloadedURL) }
        let resolver = StubPodcastResolver(episode: ResolvedPodcastEpisode(
            audioURL: "https://cdn.example.com/audio/7.mp3",
            episodeTitle: "Episode 7",
            showName: "Two Hosts",
            artworkURL: nil,
            episodeDescription: nil,
            durationSeconds: 60,
            releaseDate: nil
        ))
        await mockSTT.configure(result: STTResult(
            text: "Hello there",
            words: [TimestampedWord(word: "Hello", startMs: 0, endMs: 200, confidence: 1)]
        ))
        let diarization = MockDiarizationService()
        await diarization.configure(result: MacParakeetDiarizationResult(
            segments: [SpeakerSegment(speakerId: "S1", startMs: 0, endMs: 200)],
            speakerCount: 1,
            speakers: [SpeakerInfo(id: "S1", label: "Speaker 1")]
        ))
        let recorder = DiarizationConstraintRecorder()
        let configuredService = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            shouldKeepDownloadedAudio: { false },
            podcastResolver: resolver,
            podcastAudioFetcher: StubPodcastAudioFetcher(fileURL: downloadedURL),
            diarizationService: nil,
            diarizationServiceFactory: DiarizationServiceFactory { constraint in
                recorder.record(constraint)
                return diarization
            }
        )

        let result = try await configuredService.transcribeURL(
            urlString: "https://podcasts.apple.com/us/podcast/two-hosts/id1?i=7",
            speakerSelection: .exact(2)
        )

        XCTAssertEqual(recorder.constraints, [.exact(2)])
        let diarizeCalled = await diarization.diarizeCalled
        XCTAssertTrue(diarizeCalled)
        let persisted = try XCTUnwrap(transcriptionRepo.fetch(id: result.id))
        XCTAssertEqual(persisted.sourceType, .podcast)
        XCTAssertEqual(persisted.speakers, [SpeakerInfo(id: "S1", label: "Speaker 1")])
    }

    func testFirstRunRejectsUnsupportedExactSpeakerCountBeforeTranscribing() async throws {
        let recorder = DiarizationConstraintRecorder()
        let configuredService = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            diarizationServiceFactory: DiarizationServiceFactory { constraint in
                recorder.record(constraint)
                return MockDiarizationService()
            }
        )

        do {
            _ = try await configuredService.transcribe(
                fileURL: URL(fileURLWithPath: "/tmp/podcast.wav"),
                audioTrackOrdinal: nil,
                speakerSelection: .exact(0)
            )
            XCTFail("Expected an unsupported speaker count to throw")
        } catch let error as SpeakerCountSelectionError {
            XCTAssertEqual(error, .unsupportedExactCount(0))
        }
        XCTAssertTrue(recorder.constraints.isEmpty)
        XCTAssertTrue(try transcriptionRepo.fetchAll().isEmpty)
        let sttCallCount = await mockSTT.transcribeCallCount
        XCTAssertEqual(sttCallCount, 0)
    }

    func testCanonicalMeetingAudioPreservesPlayableDurationIndependentOfWordTimings() async throws {
        for wordEnd in [nil, 200, 90_000] as [Int?] {
            var original = Transcription(
                id: UUID(), fileName: "part.wav", filePath: "/tmp/part.wav",
                status: .processing, sourceType: .meeting
            )
            original.durationMs = 30_000
            try transcriptionRepo.save(original)
            let words = wordEnd.map {
                [TimestampedWord(word: "Fresh", startMs: 0, endMs: $0, confidence: 1)]
            } ?? []
            await mockSTT.configure(result: STTResult(text: words.isEmpty ? "" : "Fresh", words: words))

            let result = try await service.retranscribe(
                existing: original, fileURL: URL(fileURLWithPath: "/tmp/part.wav"), source: .meeting
            )
            let persisted = try XCTUnwrap(transcriptionRepo.fetch(id: original.id))
            XCTAssertEqual(result.durationMs, 30_000, "Audio duration must not follow word extent \(String(describing: wordEnd))")
            XCTAssertEqual(persisted.durationMs, 30_000)
            XCTAssertNotNil(persisted.rawTranscript, "Successful silence remains a completed first transcript")
        }
    }

    func testCanonicalMeetingAudioUsesMeetingSpeakerPreference() async throws {
        for meetingEnabled in [true, false] {
            let original = Transcription(
                id: UUID(), fileName: "part.wav", filePath: "/tmp/part.wav",
                status: .processing, sourceType: .meeting
            )
            try transcriptionRepo.save(original)
            await mockSTT.configure(result: STTResult(
                text: "Fresh", words: [TimestampedWord(word: "Fresh", startMs: 0, endMs: 200, confidence: 1)]
            ))
            let diarization = MockDiarizationService()
            await diarization.configure(result: MacParakeetDiarizationResult(
                segments: [], speakerCount: 0, speakers: []
            ))
            let configuredService = TranscriptionService(
                audioProcessor: mockAudio, sttTranscriber: mockSTT,
                transcriptionRepo: transcriptionRepo,
                shouldDiarize: { !meetingEnabled },
                shouldDiarizeMeetings: { meetingEnabled },
                diarizationService: diarization,
                meetingArtifactStore: nil, meetingAutomationHookRunner: nil
            )
            _ = try await configuredService.retranscribe(
                existing: original, fileURL: URL(fileURLWithPath: "/tmp/part.wav"), source: .meeting
            )
            let called = await diarization.diarizeCalled
            XCTAssertEqual(called, meetingEnabled, "Meeting audio must not inherit the file speaker setting")
        }
    }

    func testRetranscribeAutomaticSpeakerCountUsesFreshUnconstrainedService() async throws {
        let original = Transcription(
            id: UUID(),
            fileName: "interview.wav",
            filePath: "/tmp/interview.wav",
            rawTranscript: "Old",
            status: .completed,
            sourceType: .file
        )
        try transcriptionRepo.save(original)
        await mockSTT.configure(result: STTResult(
            text: "Fresh",
            words: [TimestampedWord(word: "Fresh", startMs: 0, endMs: 200, confidence: 1)]
        ))
        let diarization = MockDiarizationService()
        await diarization.configure(result: MacParakeetDiarizationResult(
            segments: [], speakerCount: 0, speakers: []
        ))
        let recorder = DiarizationConstraintRecorder()
        let configuredService = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            shouldDiarize: { false },
            diarizationServiceFactory: DiarizationServiceFactory { constraint in
                recorder.record(constraint)
                return diarization
            }
        )

        _ = try await configuredService.retranscribe(
            existing: original,
            fileURL: URL(fileURLWithPath: "/tmp/interview.wav"),
            source: .file,
            speechEngineOverride: nil,
            speakerSelection: .automatic
        )

        XCTAssertEqual(recorder.constraints.count, 1)
        XCTAssertNil(recorder.constraints[0])
        let automaticDiarizeCalled = await diarization.diarizeCalled
        XCTAssertTrue(automaticDiarizeCalled)
    }

    func testRetranscribeMeetingExactCountConstrainsOnlySystemDiarization() async throws {
        let recording = try makeDualSourceMeetingRecording(displayName: "Exact remote speakers")
        defer { try? FileManager.default.removeItem(at: recording.folderURL) }
        let original = Transcription(
            id: UUID(),
            fileName: recording.displayName,
            filePath: recording.mixedAudioURL.path,
            rawTranscript: "Old",
            status: .completed,
            sourceType: .meeting
        )
        try transcriptionRepo.save(original)
        await mockSTT.configureSequence(results: meetingSourceSTTResults())
        let diarization = MockDiarizationService()
        await diarization.configure(result: MacParakeetDiarizationResult(
            segments: [SpeakerSegment(speakerId: "S1", startMs: 0, endMs: 200)],
            speakerCount: 1,
            speakers: [SpeakerInfo(id: "S1", label: "Speaker 1")]
        ))
        let recorder = DiarizationConstraintRecorder()
        let configuredService = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            shouldDiarizeMeetings: { false },
            diarizationServiceFactory: DiarizationServiceFactory { constraint in
                recorder.record(constraint)
                return diarization
            }
        )

        let result = try await configuredService.retranscribeMeeting(
            existing: original,
            recording: recording,
            speechEngineOverride: nil,
            speakerSelection: .exact(4)
        )

        XCTAssertEqual(recorder.constraints, [.exact(4)])
        let meetingDiarizeCalled = await diarization.diarizeCalled
        XCTAssertTrue(meetingDiarizeCalled)
        XCTAssertEqual(result.speakers?.first, SpeakerInfo(id: "microphone", label: "Me"))
        XCTAssertEqual(result.speakers?.dropFirst().map(\.id), ["system:S1"])
    }

    func testRetranscribeMeetingDoesNotCreateConstrainedDiarizerWithoutSystemTrack() async throws {
        let recording = try makeOneSourceMeetingRecording(displayName: "Microphone only")
        defer { try? FileManager.default.removeItem(at: recording.folderURL) }
        let original = Transcription(
            id: UUID(),
            fileName: recording.displayName,
            filePath: recording.mixedAudioURL.path,
            rawTranscript: "Old",
            status: .completed,
            sourceType: .meeting
        )
        try transcriptionRepo.save(original)
        await mockSTT.configure(result: STTResult(
            text: "Only me",
            words: [TimestampedWord(word: "Only", startMs: 0, endMs: 200, confidence: 1)]
        ))
        let recorder = DiarizationConstraintRecorder()
        let configuredService = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            diarizationServiceFactory: DiarizationServiceFactory { constraint in
                recorder.record(constraint)
                return MockDiarizationService()
            }
        )

        let result = try await configuredService.retranscribeMeeting(
            existing: original,
            recording: recording,
            speechEngineOverride: nil,
            speakerSelection: .exact(2)
        )

        XCTAssertTrue(recorder.constraints.isEmpty)
        XCTAssertEqual(result.speakers, [SpeakerInfo(id: "microphone", label: "Me")])
    }

    func testRetranscribeAtomicallyInvalidatesOldCardBeforeListingNewTranscript() async throws {
        let original = Transcription(
            fileName: "meeting.m4a",
            filePath: "/tmp/meeting.m4a",
            rawTranscript: "Old decision that must not remain discoverable.",
            status: .completed,
            sourceType: .meeting
        )
        try transcriptionRepo.save(original)
        try segmentRepo.replaceSegments(for: original)
        try cardRepo.save(
            Card(
                transcriptionId: original.id,
                cardSchemaVersion: Card.currentSchemaVersion,
                transcriptHash: CardContentFingerprint.transcriptHash(for: original),
                segmenterVersion: KnowledgeSegmenter.currentVersion,
                promptVersion: Card.currentPromptVersion,
                model: "old-model",
                generatedAt: Date(),
                synopsis: "Old decision that must not remain discoverable.",
                topics: ["obsolete"],
                decisions: [],
                actions: []
            )
        )
        await mockSTT.configure(result: STTResult(text: "Entirely new canonical transcript."))

        _ = try await service.retranscribe(
            existing: original,
            fileURL: URL(fileURLWithPath: "/tmp/meeting.m4a"),
            source: .meeting
        )

        XCTAssertNil(try cardRepo.fetch(transcriptionId: original.id))
        XCTAssertTrue(try cardRepo.list(CardListQuery(limit: 10)).isEmpty)
        XCTAssertEqual(
            try segmentRepo.fetch(transcriptionId: original.id).map(\.text),
            ["Entirely new canonical transcript."]
        )
    }

    func testRetranscribeReplacementFailureNeverLeavesOldSegmentsDiscoverable() async throws {
        let original = Transcription(
            id: UUID(),
            fileName: "lecture.mp3",
            filePath: "/tmp/lecture.mp3",
            rawTranscript: "stale searchable transcript",
            status: .completed,
            sourceType: .file
        )
        try transcriptionRepo.save(original)
        try segmentRepo.replaceSegments(for: original)
        let staleQuery = SegmentSearchQuery(query: "stale", limit: 10)
        let originalHits: [SegmentSearchHit] = try segmentRepo.search(staleQuery)
        let originalIDs: [UUID] = originalHits.map(\.transcriptionId)
        XCTAssertEqual(originalIDs, [original.id])

        let words: [TimestampedWord] = [
            TimestampedWord(word: "fresh", startMs: 0, endMs: 100, confidence: 1),
            TimestampedWord(word: "canonical", startMs: 110, endMs: 220, confidence: 1),
            TimestampedWord(word: "transcript", startMs: 230, endMs: 340, confidence: 1),
        ]
        let freshResult = STTResult(
            text: "fresh canonical transcript",
            words: words
        )
        await mockSTT.configure(result: freshResult)
        let failingIndexService = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            segmentRepo: FailingReplaceSegmentRepository(delegate: segmentRepo)
        )

        let result = try await failingIndexService.retranscribe(
            existing: original,
            fileURL: URL(fileURLWithPath: "/tmp/lecture.mp3"),
            source: .file
        )

        XCTAssertEqual(result.rawTranscript, "fresh canonical transcript")
        let persisted = try transcriptionRepo.fetch(id: original.id)
        XCTAssertEqual(persisted?.rawTranscript, "fresh canonical transcript")
        let staleHits: [SegmentSearchHit] = try segmentRepo.search(staleQuery)
        XCTAssertTrue(staleHits.isEmpty)
        let indexedRows: [Segment] = try segmentRepo.fetch(transcriptionId: original.id)
        XCTAssertTrue(indexedRows.isEmpty)
    }

    func testRetranscribeExistingFileFailureLeavesOriginalRowIntact() async throws {
        let original = Transcription(
            id: UUID(),
            fileName: "lecture.mp3",
            filePath: "/tmp/lecture.mp3",
            rawTranscript: "Old transcript",
            status: .completed,
            sourceType: .file
        )
        try transcriptionRepo.save(original)
        await mockSTT.configure(error: STTError.transcriptionFailed("Model error"))

        do {
            _ = try await service.retranscribe(
                existing: original,
                fileURL: URL(fileURLWithPath: "/tmp/lecture.mp3"),
                source: .file,
                onProgress: nil
            )
            XCTFail("Should have thrown")
        } catch let error as STTError {
            guard case .transcriptionFailed = error else {
                return XCTFail("Unexpected STT error: \(error)")
            }
        }

        let all = try transcriptionRepo.fetchAll(limit: nil)
        XCTAssertEqual(all.count, 1)
        XCTAssertEqual(all[0].id, original.id)
        XCTAssertEqual(all[0].rawTranscript, "Old transcript")
        XCTAssertEqual(all[0].status, .completed)
        XCTAssertNil(all[0].errorMessage)
    }

    func testTranscribeURLDownloadFailureEmitsDownloadStageTelemetry() async throws {
        let telemetry = TelemetrySpy()
        Telemetry.configure(telemetry)
        defer { Telemetry.configure(NoOpTelemetryService()) }
        let downloader = FailingYouTubeDownloader(
            error: YouTubeDownloadError.downloadFailed("yt-dlp failed")
        )

        let service = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            youtubeDownloader: downloader
        )

        do {
            _ = try await service.transcribeURL(urlString: "https://youtu.be/dQw4w9WgXcQ")
            XCTFail("Should have thrown")
        } catch let error as YouTubeDownloadError {
            guard case .downloadFailed = error else {
                return XCTFail("Unexpected download error: \(error)")
            }
        }

        let events = telemetry.snapshot()
        let failedEvent = events.reversed().first {
            if case .transcriptionFailed = $0 { return true }
            return false
        }
        guard case .transcriptionFailed(let source, let stage, let errorType, _) = try XCTUnwrap(failedEvent) else {
            return XCTFail("Expected transcription_failed telemetry")
        }
        XCTAssertEqual(source, .youtube)
        XCTAssertEqual(stage, .download)
        XCTAssertEqual(errorType, "YouTubeDownloadError.downloadFailed")
    }

    private func timestampedWords(from transcript: String) -> [TimestampedWord] {
        var startMs = 0
        return transcript.split(whereSeparator: \.isWhitespace).map { word in
            let cleanWord = String(word).trimmingCharacters(in: .punctuationCharacters)
            let endMs = startMs + 180
            defer { startMs = endMs + 40 }
            return TimestampedWord(word: cleanWord, startMs: startMs, endMs: endMs, confidence: 0.95)
        }
    }

    private func makeOneSourceMeetingRecording(
        displayName: String,
        startContext: MeetingStartContext? = nil,
        meetingTypeId: UUID? = nil,
        captureReport: MeetingCaptureReport? = nil,
        durationSeconds: TimeInterval = 3,
        startedAt: Date? = nil,
        audioRetentionStartedAt: Date? = nil,
        titleOverride: String? = nil,
        userNotes: String? = nil,
        calendarEventSnapshot: MeetingCalendarSnapshot? = nil
    ) throws -> MeetingRecordingOutput {
        let recordingFolder = URL(fileURLWithPath: AppPaths.tempDir)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: recordingFolder, withIntermediateDirectories: true)

        let mixedURL = recordingFolder.appendingPathComponent("meeting-playback.m4a")
        let microphoneURL = recordingFolder.appendingPathComponent("microphone-raw.m4a")
        let systemURL = recordingFolder.appendingPathComponent("system-raw.m4a")
        XCTAssertTrue(FileManager.default.createFile(atPath: mixedURL.path, contents: Data("mixed".utf8)))
        XCTAssertTrue(FileManager.default.createFile(atPath: microphoneURL.path, contents: Data("microphone".utf8)))

        return MeetingRecordingOutput(
            sessionID: UUID(),
            displayName: displayName,
            folderURL: recordingFolder,
            mixedAudioURL: mixedURL,
            microphoneAudioURL: microphoneURL,
            systemAudioURL: systemURL,
            durationSeconds: durationSeconds,
            sourceAlignment: MeetingSourceAlignment(
                meetingOriginHostTime: nil,
                microphone: .init(
                    firstHostTime: nil,
                    lastHostTime: nil,
                    startOffsetMs: 0,
                    writtenFrameCount: Int64((durationSeconds * 48_000).rounded()),
                    sampleRate: 48_000
                ),
                system: nil
            ),
            captureReport: captureReport,
            startContext: startContext,
            userNotes: userNotes,
            calendarEventSnapshot: calendarEventSnapshot,
            meetingTypeId: meetingTypeId,
            startedAt: startedAt,
            audioRetentionStartedAt: audioRetentionStartedAt,
            titleOverride: titleOverride
        )
    }

    private func makeDualSourceMeetingRecording(
        displayName: String,
        readinessFactory: ((URL) -> (URL, MeetingCleanedMicrophoneReadiness))? = nil
    ) throws -> MeetingRecordingOutput {
        let recordingFolder = URL(fileURLWithPath: AppPaths.tempDir)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: recordingFolder, withIntermediateDirectories: true)
        let readiness = readinessFactory?(recordingFolder)
        return try makeDualSourceMeetingRecording(
            displayName: displayName,
            folderURL: recordingFolder,
            cleanedURL: readiness?.0,
            readiness: readiness?.1
        )
    }

    private func makeCalendarSnapshot(attendeeCount: Int) -> MeetingCalendarSnapshot {
        MeetingCalendarSnapshot(
            confidence: .confirmed,
            eventIdentifier: "event-\(attendeeCount)",
            title: "Sync",
            scheduledStartAt: Date(timeIntervalSince1970: 1_700_000_000),
            scheduledEndAt: Date(timeIntervalSince1970: 1_700_003_600),
            attendees: (0..<attendeeCount).map {
                MeetingCalendarPerson(name: "Attendee \($0)", email: "attendee\($0)@example.com")
            }
        )
    }

    private func makeDualSourceMeetingRecording(
        displayName: String,
        folderURL: URL,
        cleanedURL: URL? = nil,
        readiness: MeetingCleanedMicrophoneReadiness? = nil,
        calendarEventSnapshot: MeetingCalendarSnapshot? = nil
    ) throws -> MeetingRecordingOutput {
        let mixedURL = folderURL.appendingPathComponent("meeting-playback.m4a")
        let microphoneURL = folderURL.appendingPathComponent("microphone-raw.m4a")
        let systemURL = folderURL.appendingPathComponent("system-raw.m4a")
        if !FileManager.default.fileExists(atPath: mixedURL.path) {
            XCTAssertTrue(FileManager.default.createFile(atPath: mixedURL.path, contents: Data("mixed".utf8)))
        }
        if !FileManager.default.fileExists(atPath: microphoneURL.path) {
            XCTAssertTrue(FileManager.default.createFile(atPath: microphoneURL.path, contents: Data("microphone".utf8)))
        }
        if !FileManager.default.fileExists(atPath: systemURL.path) {
            XCTAssertTrue(FileManager.default.createFile(atPath: systemURL.path, contents: Data("system".utf8)))
        }

        return MeetingRecordingOutput(
            sessionID: UUID(),
            displayName: displayName,
            folderURL: folderURL,
            mixedAudioURL: mixedURL,
            microphoneAudioURL: microphoneURL,
            systemAudioURL: systemURL,
            cleanedMicrophoneAudioURL: cleanedURL,
            cleanedMicrophoneReadiness: readiness,
            durationSeconds: 2.0,
            sourceAlignment: MeetingSourceAlignment(
                meetingOriginHostTime: nil,
                microphone: .init(
                    firstHostTime: nil,
                    lastHostTime: nil,
                    startOffsetMs: 0,
                    writtenFrameCount: 32_000,
                    sampleRate: 16_000
                ),
                system: .init(
                    firstHostTime: nil,
                    lastHostTime: nil,
                    startOffsetMs: 0,
                    writtenFrameCount: 32_000,
                    sampleRate: 16_000
                )
            ),
            calendarEventSnapshot: calendarEventSnapshot
        )
    }

    private func meetingSourceSTTResults() -> [STTResult] {
        [
            STTResult(text: "local words", words: [
                TimestampedWord(word: "local", startMs: 0, endMs: 200, confidence: 0.9),
            ]),
            STTResult(text: "remote words", words: [
                TimestampedWord(word: "remote", startMs: 0, endMs: 200, confidence: 0.9),
            ]),
        ]
    }

    private func makeVoiceprintMeetingService(
        throwOnEvaluate: Bool = false
    ) async throws -> (TranscriptionService, MeetingVoiceprintSpy, SpeakerEmbedding) {
        await mockSTT.configureSequence(results: meetingSourceSTTResults())
        let embedding = try XCTUnwrap(SpeakerEmbedding(
            rawVector: [1] + [Float](repeating: 0, count: SpeakerEmbedding.dimension - 1),
            identity: SpeakerModelIdentity(
                embeddingModelId: "test-meeting-voice", aggregationProfileId: "test-meeting-config"
            )
        ))
        let diarization = MockDiarizationService()
        await diarization.configure(result: MacParakeetDiarizationResult(
            segments: [
                SpeakerSegment(speakerId: "S1", startMs: 0, endMs: 200),
                // This cluster wins no words and must not reach voice matching.
                SpeakerSegment(speakerId: "S2", startMs: 1000, endMs: 1200),
            ],
            speakerCount: 2,
            speakers: [SpeakerInfo(id: "S1", label: "Speaker 1"), SpeakerInfo(id: "S2", label: "Speaker 2")],
            speakerEmbeddings: ["S1": embedding, "S2": embedding],
            speechMsBySpeaker: ["S1": 200, "S2": 200]
        ))
        let spy = MeetingVoiceprintSpy(transcriptions: transcriptionRepo, throwOnEvaluate: throwOnEvaluate)
        let service = TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            shouldDiarizeMeetings: { true },
            diarizationService: diarization,
            meetingArtifactStore: nil,
            meetingAutomationHookRunner: nil,
            speakerVoiceprints: spy
        )
        return (service, spy, embedding)
    }

    private func makeTranscriptionService(cleanedMicTimeoutSeconds: TimeInterval) -> TranscriptionService {
        TranscriptionService(
            audioProcessor: mockAudio,
            sttTranscriber: mockSTT,
            transcriptionRepo: transcriptionRepo,
            meetingArtifactStore: nil,
            meetingAutomationHookRunner: nil,
            meetingCleanedMicrophoneReadinessPolicy: .init(
                floorSeconds: cleanedMicTimeoutSeconds,
                durationMultiplier: 0,
                capSeconds: cleanedMicTimeoutSeconds
            )
        )
    }

    private func XCTAssertDiagnosticLogContains(
        sessionID: UUID,
        reason: MeetingCleanedMicrophoneRoutingReason,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let log = (try? String(
            contentsOf: AudioCaptureDiagnostics.diagnosticLogURL(),
            encoding: .utf8
        )) ?? ""
        let expectedSession = "session=\(sessionID.uuidString)"
        let expectedReason = "reason=\(reason.rawValue)"
        let found = log.split(separator: "\n").contains { line in
            line.contains("meeting_cleaned_mic_source")
                && line.contains(expectedSession)
                && line.contains(expectedReason)
        }
        XCTAssertTrue(
            found,
            "Expected diagnostic log to contain session \(sessionID) and reason \(reason.rawValue); log was:\n\(log)",
            file: file,
            line: line
        )
    }

    private func telemetryProps(for spec: TelemetryEventSpec) throws -> [String: String] {
        let event = TelemetryEvent(
            spec: spec,
            appVer: "test",
            osVer: "test",
            locale: "en-US",
            chip: "test",
            session: "test"
        )
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let data = try encoder.encode(event)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try XCTUnwrap(json["props"] as? [String: String])
    }

    private func makeTempDownloadedAudio(fileExtension: String = "m4a") throws -> URL {
        try AppPaths.ensureDirectories()
        let url = URL(fileURLWithPath: AppPaths.tempDir)
            .appendingPathComponent("downloaded-\(UUID().uuidString).\(fileExtension)")
        let created = FileManager.default.createFile(atPath: url.path, contents: Data("audio".utf8))
        XCTAssertTrue(created)
        return url
    }
}
