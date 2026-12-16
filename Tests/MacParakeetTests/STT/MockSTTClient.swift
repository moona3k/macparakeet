import Foundation
@testable import MacParakeetCore

private struct PreviewCallWaiter {
    let id: UUID
    let minimumCount: Int
    let continuation: CheckedContinuation<Bool, Never>
}

public actor MockSTTClient: STTClientProtocol, STTDictationPreviewTranscribing, SpeechEngineRoutedTranscribing, STTLiveDictationTranscribing, SpeechEngineSwitching, SpeechEngineTelemetryAttributing, SpeechEngineRoutedWarmUpManaging {
    public var transcribeResult: STTResult?
    public var transcribeError: Error?
    public var transcribeCallCount = 0
    public var lastAudioPath: String?
    public var lastJob: STTJobKind?
    public var audioPaths: [String] = []
    public var jobs: [STTJobKind] = []
    public var speechEngineSelections: [SpeechEngineSelection] = []
    public var warmUpCalled = false
    public var warmUpCallCount = 0
    public var routedWarmUpSelections: [SpeechEngineSelection] = []
    public var routedReadinessSelections: [SpeechEngineSelection] = []
    /// Counts calls to `backgroundWarmUp()` itself (before its internal dedup),
    /// so a test can assert the *ViewModel* didn't re-enter — `warmUpCallCount`
    /// alone is masked by this mock's own `backgroundWarmUpTask != nil` guard.
    public var backgroundWarmUpCallCount = 0
    public var warmUpError: Error?
    public var warmUpFailuresBeforeSuccess: Int = 0
    public var warmUpProgressPhases: [String]?
    public var warmUpHangIndefinitely = false
    /// Delay before `warmUp` finishes, to hold onboarding in its loading state.
    public var warmUpDelay: Duration?
    public var clearModelCacheCalled = false
    public var shutdownCalled = false
    public var speechEngineSwitches: [SpeechEnginePreference] = []
    public var speechEngineSwitchError: Error?
    public var speechEngineSwitchProgressMessages: [String] = []
    public var speechEngineSwitchHangIndefinitely = false
    private var speechEngineSwitchHangContinuations: [CheckedContinuation<Void, Error>] = []
    /// Set only after a hung switch resumes and cooperative cancellation is
    /// checked — models `STTRuntime` persisting the new engine. Leave-then-late
    /// success must leave this nil.
    public var committedSpeechEnginePreference: SpeechEnginePreference?
    public var parakeetModelVariantSwitches: [ParakeetModelVariant] = []
    public var parakeetModelVariantSwitchError: Error?
    public var nemotronModelVariantSwitches: [NemotronModelVariant] = []
    public var nemotronModelVariantSwitchError: Error?
    public var cohereModelVariantSwitches: [CohereModelVariant] = []
    public var cohereModelVariantSwitchError: Error?
    public var liveBeginError: Error?
    public var liveAppendError: Error?
    public var liveFinishError: Error?
    public var liveFinishResult: STTResult?
    public var liveBeginCallCount = 0
    public var liveAppendCallCount = 0
    public var liveFinishCallCount = 0
    public var liveCancelCallCount = 0
    public var liveAppendedSamples: [[Float]] = []
    public var previewResult: STTResult?
    public var previewError: Error?
    public var previewCallCount = 0
    public var previewCancelCallCount = 0
    public var previewSamples: [[Float]] = []
    public var previewSelections: [SpeechEngineSelection] = []
    public var liveEnabled = false
    public var telemetryAttribution: SpeechEngineTelemetryAttribution?
    private var warmUpState: STTWarmUpState = .idle
    private var warmUpObservers: [UUID: AsyncStream<STTWarmUpState>.Continuation] = [:]
    private var backgroundWarmUpTask: Task<Void, Never>?
    private var queuedTranscribeResults: [STTResult] = []
    private var queuedTranscribeErrors: [Error] = []
    private var queuedPreviewResults: [STTResult] = []
    private var transcribeProgressUpdates: [(current: Int, total: Int)] = []
    private var liveSessionID: UUID?
    private var livePartialHandler: (@Sendable (String) -> Void)?
    private var liveAppendsHeld = false
    private var liveAppendHoldContinuations: [CheckedContinuation<Void, Never>] = []
    private var previewHeld = false
    private var previewReleasesOnCancel = true
    private var previewHoldContinuations: [CheckedContinuation<Void, Never>] = []
    private var previewCallWaiters: [PreviewCallWaiter] = []

    private var transcribeHook: (@Sendable () async -> Void)?

    public func setTranscribeHook(_ hook: @escaping @Sendable () async -> Void) {
        transcribeHook = hook
    }

    public init() {}

    public func configureTelemetryAttribution(_ attribution: SpeechEngineTelemetryAttribution?) {
        telemetryAttribution = attribution
    }

    public func currentSpeechEngineTelemetryAttribution() async -> SpeechEngineTelemetryAttribution? {
        telemetryAttribution
    }

    public func configure(result: STTResult) {
        self.transcribeResult = result
        self.transcribeError = nil
        self.queuedTranscribeResults = []
        self.queuedTranscribeErrors = []
    }

    public func configure(error: Error) {
        self.transcribeError = error
        self.transcribeResult = nil
        self.queuedTranscribeResults = []
        self.queuedTranscribeErrors = []
    }

    public func configureSequence(results: [STTResult]) {
        self.queuedTranscribeResults = results
        self.queuedTranscribeErrors = []
        self.transcribeError = nil
        self.transcribeResult = nil
    }

    public func configureSequence(errors: [Error]) {
        self.queuedTranscribeErrors = errors
        self.queuedTranscribeResults = []
        self.transcribeError = nil
        self.transcribeResult = nil
    }

    public func configureTranscribeProgress(_ updates: [(current: Int, total: Int)]) {
        transcribeProgressUpdates = updates
    }

    public func configureWarmUp(error: Error? = nil, progressPhases: [String]? = nil) {
        self.warmUpError = error
        self.warmUpProgressPhases = progressPhases
    }

    public func configureWarmUpProgressDelay(_ delay: Duration) {
        self.warmUpDelay = delay
    }

    public func configureWarmUpFailuresBeforeSuccess(_ count: Int) {
        self.warmUpFailuresBeforeSuccess = max(0, count)
    }

    /// Make `warmUp` hang until cancelled, simulating a stalled first-run model
    /// download. Lets the onboarding stall watchdog be tested deterministically.
    public func configureWarmUpHangIndefinitely() {
        self.warmUpHangIndefinitely = true
    }

    /// Make `setSpeechEngine` wait on a continuation until
    /// `completeHungSpeechEngineSwitch` resumes it. Models a Core ML compile
    /// that has not returned yet (issue #952).
    public func configureSpeechEngineSwitchHang() {
        speechEngineSwitchHangIndefinitely = true
    }

    public func completeHungSpeechEngineSwitch(error: Error? = nil) {
        let continuations = speechEngineSwitchHangContinuations
        speechEngineSwitchHangContinuations.removeAll()
        for continuation in continuations {
            if let error {
                continuation.resume(throwing: error)
            } else {
                continuation.resume()
            }
        }
    }

    public func committedSpeechEnginePreferenceSnapshot() -> SpeechEnginePreference? {
        committedSpeechEnginePreference
    }

    public func transcribe(
        audioPath: String,
        job: STTJobKind,
        onProgress: (@Sendable (Int, Int) -> Void)? = nil
    ) async throws -> STTResult {
        transcribeCallCount += 1
        await transcribeHook?()
        lastAudioPath = audioPath
        lastJob = job
        audioPaths.append(audioPath)
        jobs.append(job)

        for update in transcribeProgressUpdates {
            onProgress?(update.current, update.total)
        }

        if !queuedTranscribeErrors.isEmpty {
            throw queuedTranscribeErrors.removeFirst()
        }

        if !queuedTranscribeResults.isEmpty {
            return queuedTranscribeResults.removeFirst()
        }

        if let error = transcribeError {
            throw error
        }

        return transcribeResult ?? STTResult(text: "Mock transcription", words: [])
    }

    public func transcribe(
        audioPath: String,
        job: STTJobKind,
        speechEngine: SpeechEngineSelection,
        onProgress: (@Sendable (Int, Int) -> Void)?
    ) async throws -> STTResult {
        speechEngineSelections.append(speechEngine)
        return try await transcribe(audioPath: audioPath, job: job, onProgress: onProgress)
    }

    public func configurePreview(result: STTResult? = nil, error: Error? = nil) {
        previewResult = result
        previewError = error
        queuedPreviewResults = []
        resetPreviewTracking()
    }

    public func configurePreview(results: [STTResult]) {
        previewResult = nil
        previewError = nil
        queuedPreviewResults = results
        resetPreviewTracking()
    }

    public func waitForPreviewCallCount(
        _ minimumCount: Int,
        timeout: Duration = .seconds(2)
    ) async -> Bool {
        guard previewCallCount < minimumCount else { return true }

        let id = UUID()
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await self.registerPreviewCallWaiter(id: id, minimumCount: minimumCount)
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return await self.timeOutPreviewCallWaiter(id: id, minimumCount: minimumCount)
            }

            let result = await group.next() ?? false
            group.cancelAll()
            return result
        }
    }

    private func registerPreviewCallWaiter(id: UUID, minimumCount: Int) async -> Bool {
        guard previewCallCount < minimumCount else { return true }

        return await withCheckedContinuation { continuation in
            if previewCallCount >= minimumCount {
                continuation.resume(returning: true)
            } else {
                previewCallWaiters.append(
                    PreviewCallWaiter(
                        id: id,
                        minimumCount: minimumCount,
                        continuation: continuation
                    ))
            }
        }
    }

    private func timeOutPreviewCallWaiter(id: UUID, minimumCount: Int) -> Bool {
        guard previewCallCount < minimumCount else { return true }
        guard let index = previewCallWaiters.firstIndex(where: { $0.id == id }) else {
            return previewCallCount >= minimumCount
        }
        let waiter = previewCallWaiters.remove(at: index)
        waiter.continuation.resume(returning: false)
        return false
    }

    private func resetPreviewTracking() {
        let waiters = previewCallWaiters
        previewCallWaiters = []
        for waiter in waiters {
            waiter.continuation.resume(returning: false)
        }
        previewCallCount = 0
        previewCancelCallCount = 0
        previewSamples = []
        previewSelections = []
        previewReleasesOnCancel = true
        releasePreviewTranscription()
    }

    public func transcribeDictationPreview(
        samples: [Float],
        speechEngine: SpeechEngineSelection
    ) async throws -> STTResult {
        previewCallCount += 1
        previewSamples.append(samples)
        previewSelections.append(speechEngine)
        resumePreviewCallWaiters()
        if previewHeld {
            await withCheckedContinuation { continuation in
                previewHoldContinuations.append(continuation)
            }
        }
        try Task.checkCancellation()
        if let previewError {
            throw previewError
        }
        if !queuedPreviewResults.isEmpty {
            return queuedPreviewResults.removeFirst()
        }
        return previewResult ?? STTResult(text: "preview", words: [], engine: speechEngine.engine)
    }

    private func resumePreviewCallWaiters() {
        let ready = previewCallWaiters.filter { $0.minimumCount <= previewCallCount }
        previewCallWaiters.removeAll { $0.minimumCount <= previewCallCount }
        for waiter in ready {
            waiter.continuation.resume(returning: true)
        }
    }

    public func holdPreviewTranscription(releaseOnCancel: Bool = true) {
        previewHeld = true
        previewReleasesOnCancel = releaseOnCancel
    }

    public func releasePreviewTranscription() {
        previewHeld = false
        let waiters = previewHoldContinuations
        previewHoldContinuations = []
        for waiter in waiters {
            waiter.resume()
        }
    }

    public func cancelDictationPreview() async {
        previewCancelCallCount += 1
        if previewReleasesOnCancel {
            releasePreviewTranscription()
        }
    }

    public func configureLive(
        result: STTResult? = nil,
        beginError: Error? = nil,
        appendError: Error? = nil,
        finishError: Error? = nil
    ) {
        liveEnabled = true
        liveFinishResult = result
        liveBeginError = beginError
        liveAppendError = appendError
        liveFinishError = finishError
        liveBeginCallCount = 0
        liveAppendCallCount = 0
        liveFinishCallCount = 0
        liveCancelCallCount = 0
        liveAppendedSamples = []
        liveSessionID = nil
        livePartialHandler = nil
        releaseLiveAppends()
    }

    public func beginLiveDictationTranscription(
        onPartial: @escaping @Sendable (String) -> Void
    ) async throws -> UUID {
        liveBeginCallCount += 1
        guard liveEnabled else {
            throw STTLiveDictationTranscriptionError.unsupportedEngine(.parakeet)
        }
        if let liveBeginError {
            throw liveBeginError
        }
        // Mirrors STTScheduler: a held append keeps the lane reserved, so a
        // new live session is refused until it returns.
        guard liveAppendHoldContinuations.isEmpty else {
            throw STTError.engineBusy
        }
        let id = UUID()
        liveSessionID = id
        livePartialHandler = onPartial
        return id
    }

    public func appendLiveDictationSamples(_ samples: [Float], sessionID: UUID) async throws {
        guard liveSessionID == sessionID else {
            throw STTLiveDictationTranscriptionError.sessionNotActive
        }
        liveAppendCallCount += 1
        liveAppendedSamples.append(samples)
        if liveAppendsHeld {
            await withCheckedContinuation { continuation in
                liveAppendHoldContinuations.append(continuation)
            }
        }
        if let liveAppendError {
            throw liveAppendError
        }
    }

    /// Suspend every subsequent live append until `releaseLiveAppends()` —
    /// lets tests overflow the service's live sample stream deterministically.
    public func holdLiveAppends() {
        liveAppendsHeld = true
    }

    public func releaseLiveAppends() {
        liveAppendsHeld = false
        let waiters = liveAppendHoldContinuations
        liveAppendHoldContinuations = []
        for waiter in waiters {
            waiter.resume()
        }
    }

    public func finishLiveDictationTranscription(sessionID: UUID) async throws -> STTResult {
        guard liveSessionID == sessionID else {
            throw STTLiveDictationTranscriptionError.sessionNotActive
        }
        liveFinishCallCount += 1
        liveSessionID = nil
        livePartialHandler = nil
        if let liveFinishError {
            throw liveFinishError
        }
        return liveFinishResult ?? STTResult(text: "Mock live transcription", words: [], engine: .nemotron)
    }

    public func cancelLiveDictationTranscription(sessionID: UUID) async {
        guard liveSessionID == sessionID else { return }
        liveCancelCallCount += 1
        liveSessionID = nil
        livePartialHandler = nil
    }

    public func emitLivePartial(_ partial: String) {
        livePartialHandler?(partial)
    }

    public func warmUp(onProgress: (@Sendable (String) -> Void)?) async throws {
        warmUpCalled = true
        warmUpCallCount += 1

        if warmUpHangIndefinitely {
            // Hang until cancelled. backgroundWarmUp()'s `catch is CancellationError`
            // branch deliberately leaves the state machine untouched, so the stream
            // emits nothing further — exactly the stall the watchdog must catch.
            try await Task.sleep(for: .seconds(3600))
        }

        if let warmUpDelay {
            try await Task.sleep(for: warmUpDelay)
        }

        if let phases = warmUpProgressPhases {
            for phase in phases {
                onProgress?(phase)
            }
        }

        if warmUpFailuresBeforeSuccess > 0 {
            warmUpFailuresBeforeSuccess -= 1
            throw STTError.engineStartFailed("warm-up failed")
        }

        if let error = warmUpError {
            throw error
        }

        ready = true
    }

    public func warmUp(
        speechEngine: SpeechEngineSelection,
        onProgress: (@Sendable (String) -> Void)?
    ) async throws {
        routedWarmUpSelections.append(speechEngine)
        try await warmUp(onProgress: onProgress)
    }

    public func backgroundWarmUp() async {
        backgroundWarmUpCallCount += 1
        if case .ready = warmUpState { return }
        if backgroundWarmUpTask != nil { return }
        prepareWarmUpStateForRetry()
        setWarmUpState(.working(message: "Checking setup requirements...", progress: nil))

        backgroundWarmUpTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.warmUp { [weak self] progressMessage in
                    Task {
                        await self?.setWarmUpState(
                            .working(
                                message: "Speech model: \(progressMessage)",
                                progress: OnboardingProgressParser.parseProgressFraction(
                                    from: "Speech model: \(progressMessage)"
                                )
                            )
                        )
                    }
                }
                await self.setWarmUpState(.ready)
            } catch is CancellationError {
                // Match STTRuntime: cancellation does not mutate the shared state machine.
            } catch {
                await self.setWarmUpState(.failed(message: error.localizedDescription))
            }
            await self.clearBackgroundWarmUpTask()
        }
    }

    public func observeWarmUpProgress() async -> (id: UUID, stream: AsyncStream<STTWarmUpState>) {
        let id = UUID()
        let stream = AsyncStream<STTWarmUpState> { continuation in
            continuation.yield(warmUpState)
            warmUpObservers[id] = continuation
            continuation.onTermination = { @Sendable _ in
                Task { [weak self] in
                    await self?.removeWarmUpObserver(id: id)
                }
            }
        }
        return (id, stream)
    }

    public func removeWarmUpObserver(id: UUID) async {
        warmUpObservers.removeValue(forKey: id)?.finish()
    }

    public func wasWarmUpCalled() -> Bool {
        warmUpCalled
    }

    public var ready = true

    public func setReady(_ value: Bool) {
        ready = value
    }

    public func isReady() async -> Bool {
        ready
    }

    public func isReady(speechEngine: SpeechEngineSelection) async -> Bool {
        routedReadinessSelections.append(speechEngine)
        return ready
    }

    public func configureSpeechEngineSwitch(error: Error?) {
        speechEngineSwitchError = error
    }

    public func speechEngineSwitchesSnapshot() -> [SpeechEnginePreference] {
        speechEngineSwitches
    }

    public func warmUpCallCountSnapshot() -> Int {
        warmUpCallCount
    }

    public func routedWarmUpSelectionsSnapshot() -> [SpeechEngineSelection] {
        routedWarmUpSelections
    }

    public func routedReadinessSelectionsSnapshot() -> [SpeechEngineSelection] {
        routedReadinessSelections
    }

    public func backgroundWarmUpCallCountSnapshot() -> Int {
        backgroundWarmUpCallCount
    }

    public func setSpeechEngine(_ preference: SpeechEnginePreference) async throws {
        try await setSpeechEngine(preference, onProgress: nil)
    }

    public func setSpeechEngine(
        _ preference: SpeechEnginePreference,
        onProgress: (@Sendable (String) -> Void)?
    ) async throws {
        speechEngineSwitches.append(preference)
        onProgress?("Preparing \(preference.displayName)...")
        speechEngineSwitchProgressMessages.append("Preparing \(preference.displayName)...")
        if speechEngineSwitchHangIndefinitely {
            // Uncancellable wait, like Core ML / `aned`. Cancellation is observed
            // only after the test resumes the continuation.
            try await withCheckedThrowingContinuation { continuation in
                speechEngineSwitchHangContinuations.append(continuation)
            }
        }
        try Task.checkCancellation()
        if let speechEngineSwitchError {
            throw speechEngineSwitchError
        }
        committedSpeechEnginePreference = preference
        ready = true
    }

    public func setParakeetModelVariant(
        _ variant: ParakeetModelVariant,
        onProgress: (@Sendable (String) -> Void)?
    ) async throws {
        parakeetModelVariantSwitches.append(variant)
        onProgress?("Preparing \(variant.modelName)...")
        if let parakeetModelVariantSwitchError {
            throw parakeetModelVariantSwitchError
        }
        ready = true
    }

    public func setNemotronModelVariant(
        _ variant: NemotronModelVariant,
        onProgress: (@Sendable (String) -> Void)?
    ) async throws {
        nemotronModelVariantSwitches.append(variant)
        onProgress?("Preparing \(variant.modelName)...")
        if let nemotronModelVariantSwitchError {
            throw nemotronModelVariantSwitchError
        }
        ready = true
    }

    public func setCohereModelVariantSwitchError(_ error: Error?) {
        cohereModelVariantSwitchError = error
    }

    public func setCohereModelVariant(
        _ variant: CohereModelVariant,
        onProgress: (@Sendable (String) -> Void)?
    ) async throws {
        cohereModelVariantSwitches.append(variant)
        onProgress?("Preparing \(variant.modelName)...")
        if let cohereModelVariantSwitchError {
            throw cohereModelVariantSwitchError
        }
    }

    public func clearModelCache() async {
        clearModelCacheCalled = true
        ready = false
        setWarmUpState(.idle)
    }

    public func shutdown() async {
        shutdownCalled = true
    }

    private func prepareWarmUpStateForRetry() {
        if case .failed = warmUpState {
            warmUpState = .idle
        }
    }

    private func setWarmUpState(_ state: STTWarmUpState) {
        if case .working = state {
            switch warmUpState {
            case .ready, .failed:
                return
            default:
                break
            }
        }
        warmUpState = state
        for (_, observer) in warmUpObservers {
            observer.yield(state)
        }
    }

    private func clearBackgroundWarmUpTask() {
        backgroundWarmUpTask = nil
    }
}
