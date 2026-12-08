import FluidAudio
import Foundation

/// Runs the optional OpenRamble Voice v3 Parakeet TDT GGUF build through
/// transcribe.cpp. It is a separate runtime from FluidAudio's Core ML
/// `AsrManager` path, so `STTRuntime` routes the `.openRamble` Parakeet variant
/// here the same way `.unified` routes to its own engine.
///
/// The model is batch-only in MacParakeet: no native live dictation, no
/// tail-window preview. One session is reused across jobs; transcribe.cpp
/// serializes compute per model.
public actor OpenRambleEngine: STTTranscribing {
    public static let modelVariant = ParakeetModelVariant.openRamble

    private var model: OpenRambleModel?
    private var loadTask: Task<OpenRambleModel, Error>?

    public init() {}

    public func transcribe(
        audioPath: String,
        job: STTJobKind,
        onProgress: (@Sendable (Int, Int) -> Void)? = nil
    ) async throws -> STTResult {
        do {
            onProgress?(0, 100)
            let samples: [Float]
            let padded =
                job == .dictation ? STTRuntime.paddedDictationSamples(audioPath: audioPath) : []
            if !padded.isEmpty {
                samples = padded
            } else {
                samples = try await Task.detached(priority: .userInitiated) {
                    try AudioConverter().resampleAudioFile(URL(fileURLWithPath: audioPath))
                }.value
            }
            try Task.checkCancellation()
            onProgress?(20, 100)
            let result = try await transcribe(samples: samples)
            onProgress?(100, 100)
            return result
        } catch {
            throw Self.mapError(error)
        }
    }

    func transcribe(samples: [Float]) async throws -> STTResult {
        let model = try await prepare()
        do {
            let transcript = try await Task.detached(priority: .userInitiated) {
                try model.run(pcm: samples)
            }.value
            // The C run cannot observe Swift cancellation; report it once the
            // run returns instead of letting the caller see a success.
            try Task.checkCancellation()
            return STTResult(
                text: transcript.text,
                words: transcript.words.map {
                    TimestampedWord(
                        word: $0.text,
                        startMs: $0.startMs,
                        endMs: $0.endMs,
                        confidence: $0.confidence
                    )
                },
                language: transcript.language,
                engine: .parakeet,
                engineVariant: Self.modelVariant.rawValue
            )
        } catch {
            throw Self.mapError(error)
        }
    }

    func prepare(onProgress: (@Sendable (String) -> Void)? = nil) async throws -> OpenRambleModel {
        if let model { return model }
        if let loadTask { return try await loadTask.value }

        onProgress?("Preparing OpenRamble...")
        try await OpenRambleModelStore.download(onProgress: onProgress)
        try Task.checkCancellation()
        // Another caller may have finished loading while the download was
        // awaited; reuse it instead of opening a second 740 MB session.
        if let model { return model }
        if let loadTask { return try await loadTask.value }
        onProgress?("Loading OpenRamble...")

        let path = OpenRambleModelStore.modelURL.path
        let task = Task.detached(priority: .userInitiated) {
            try OpenRambleModel(path: path)
        }
        loadTask = task
        do {
            let model = try await task.value
            self.model = model
            loadTask = nil
            return model
        } catch {
            loadTask = nil
            throw Self.mapError(error)
        }
    }

    public func unload() async {
        loadTask?.cancel()
        _ = try? await loadTask?.value
        loadTask = nil
        guard let model else { return }
        self.model = nil
        // close() waits on the compute lock, so keep it off the actor: an
        // in-flight run must not block routing or UI calls here.
        await Task.detached(priority: .utility) { model.close() }.value
    }

    public func isReady() -> Bool {
        model != nil
    }

    private static func mapError(_ error: Error) -> Error {
        if error is CancellationError { return error }
        if let sttError = error as? STTError { return sttError }
        if let openRambleError = error as? OpenRambleError {
            return STTError.transcriptionFailed(openRambleError.localizedDescription)
        }
        return STTError.transcriptionFailed(error.localizedDescription)
    }
}
