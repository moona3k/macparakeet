import AVFoundation
import CoreML
import FluidAudio
import Foundation
import os

/// Wraps FluidAudio's `CoherePipeline` (Cohere Transcribe, Conformer encoder +
/// lightweight Transformer decoder converted to Core ML by Fluid Inference).
/// One engine instance serves one ``CohereModelVariant``, chosen at
/// construction:
/// - **03-2026** (default): 2B, INT8 encoder, the 108-slot v2 decoder and
///   MacParakeet's own truncation chunking. No word timestamps, so
///   `STTResult.words` is empty.
/// - **2.0 Nano** (450M, INT8) and **2.0** (2B, FP16): the 256-slot v4 decoder,
///   FluidAudio's `transcribeLong` windowing, and word timings from the
///   checkpoint's alignment head in `STTResult.words`.
///
/// Every variant is a **batch, record-then-transcribe** engine: it has no
/// streaming/partial path, so it does not conform to ``NativeLiveDictating``.
///
/// ## Compute policy
/// The big INT8 encoder behaves very differently per Core ML backend:
/// - **`.gpu`** (`.all`): warm ~0.4–0.6 s. Core ML specializes the
///   graph on the **first transcribe of every launch (~115 s, not cached)**, so
///   we pay it in the background via a launch warm-up; for a resident app that
///   is once per session, then every dictation is fast.
/// - **`.ane`** (`cpuAndNeuralEngine`, default): warm ~1.3–1.6 s after Core
///   ML preparation. Fresh app processes can still pay a cold preparation
///   cost, but this avoids the GPU path's uncached per-launch specialization
///   and leaves the GPU free for the LLM formatter.
/// NOTE: most apparent slowness in development is the unoptimized **Debug**
/// build — the per-step decoder + mel hot path runs ~9× slower than release.
/// Always judge latency from a release build.
public actor CohereTranscribeEngine: STTTranscribing {

    /// Core ML compute-unit policy for the Cohere models. See the type doc for
    /// the latency/cold-start tradeoff measured in the Phase-0 spike.
    public enum ComputePolicy: String, CaseIterable, Sendable {
        /// `cpuAndNeuralEngine` — default. Warm ~1.3–1.6 s after Core ML
        /// preparation; avoids the GPU path's recurring per-launch specialization.
        case ane
        /// `.all` — warm ~0.4–0.6 s; ~115 s graph specialization on the
        /// first transcribe of every launch (not cached), hidden by launch warm-up.
        case gpu

        public static let defaultsKey = "cohereComputePolicy"

        public static func current(defaults: UserDefaults = .standard) -> ComputePolicy {
            guard let raw = defaults.string(forKey: defaultsKey),
                let policy = ComputePolicy(rawValue: raw)
            else {
                return .ane
            }
            return policy
        }

        /// Persist this policy as the user's Cohere compute preference. The
        /// engine re-reads it via `current(defaults:)` the next time it is
        /// constructed (`STTRuntime.ensureCohereEngine`), so a change takes
        /// effect on the next Cohere load — it does not reconfigure a live
        /// engine, whose `computePolicy` is captured once at construction.
        public func save(to defaults: UserDefaults = .standard) {
            defaults.set(rawValue, forKey: Self.defaultsKey)
        }

        var computeUnits: MLComputeUnits {
            switch self {
            case .ane: return .cpuAndNeuralEngine
            case .gpu: return .all
            }
        }
    }

    private let logger = Logger(subsystem: "com.macparakeet.core", category: "CohereTranscribeEngine")

    /// The checkpoint this engine loads. Fixed for the engine's lifetime; the
    /// runtime builds a new engine to switch checkpoints.
    public nonisolated let modelVariant: CohereModelVariant
    private let computePolicy: ComputePolicy
    /// Default transcription language. Cohere requires the language up front
    /// (no auto-detect); English is the Phase-1 default. A per-call override is
    /// threaded through ``transcribe(audioURL:job:language:onProgress:)``.
    private let defaultLanguage: CohereAsrConfig.Language

    /// `CoherePipeline` is itself an actor and holds no per-call mutable state
    /// (it takes `LoadedModels` as an argument), so a single instance serves
    /// every job kind (dictation, file, meeting) safely. Cohere is batch-only,
    /// so transcriptions are serialized by ``transcriptionPermit`` rather than
    /// racing multiple `CoherePipeline` calls through the same loaded models.
    private let pipeline = CoherePipeline()
    private let transcriptionPermit = AsyncPermit()
    private var models: CoherePipeline.LoadedModels?
    private var initializationTask: Task<Void, Error>?
    private var activeLoadID: UUID?

    public init(
        modelVariant: CohereModelVariant = SpeechEnginePreference.defaultCohereModelVariant,
        computePolicy: ComputePolicy = .ane,
        defaultLanguage: CohereAsrConfig.Language = .english
    ) {
        self.modelVariant = modelVariant
        self.computePolicy = computePolicy
        self.defaultLanguage = defaultLanguage
    }

    /// Convenience initializer for callers that resolve a language as a string
    /// code (e.g. the CLI, which must not import FluidAudio to name
    /// `CohereAsrConfig.Language`). Unknown or empty codes fall back to English,
    /// matching the no-auto-detect Phase-1 default. The code becomes the engine's
    /// default language for the no-`language:` `transcribe(audioPath:job:)` path.
    public init(
        modelVariant: CohereModelVariant = SpeechEnginePreference.defaultCohereModelVariant,
        computePolicy: ComputePolicy = .ane,
        defaultLanguageCode: String?
    ) {
        self.modelVariant = modelVariant
        self.computePolicy = computePolicy
        self.defaultLanguage = Self.cohereLanguage(defaultLanguageCode) ?? .english
    }

    // MARK: - Languages

    /// The languages Cohere Transcribe supports, as `(code, displayName)` pairs
    /// (e.g. `("en", "English")`). Source of truth is FluidAudio's
    /// `CohereAsrConfig.Language`; exposed here so UI layers can offer a picker
    /// without importing FluidAudio. Cohere has no auto-detect — one must be set.
    public static var supportedLanguages: [(code: String, name: String)] {
        CohereAsrConfig.Language.allCases.map { ($0.rawValue, $0.englishName) }
    }

    // MARK: - Transcription

    public func transcribe(
        audioPath: String,
        job: STTJobKind,
        onProgress: (@Sendable (Int, Int) -> Void)? = nil
    ) async throws -> STTResult {
        try await transcribe(
            audioURL: URL(fileURLWithPath: audioPath),
            job: job,
            language: nil,
            onProgress: onProgress
        )
    }

    public func transcribe(
        audioURL: URL,
        job: STTJobKind,
        language: String?,
        onProgress: (@Sendable (Int, Int) -> Void)? = nil
    ) async throws -> STTResult {
        try await transcriptionPermit.wait()
        defer { transcriptionPermit.signal() }

        do {
            // Lazy path (CLI, or first dictation before background warm-up
            // finished): log model-load progress to the console.
            try await prepare(onProgress: { [logger] message in
                logger.notice("cohere_prepare \(message, privacy: .public)")
            })
            guard let models else { throw STTError.modelNotLoaded }

            onProgress?(0, 100)
            try Task.checkCancellation()
            let resamplingTask = Task.detached(priority: .userInitiated) {
                try AudioConverter().resampleAudioFile(audioURL)
            }
            let samples = try await withTaskCancellationHandler {
                try await resamplingTask.value
            } onCancel: {
                resamplingTask.cancel()
            }
            onProgress?(40, 100)
            try Task.checkCancellation()

            let resolvedLanguage = Self.cohereLanguage(language) ?? defaultLanguage
            switch modelVariant {
            case .march2026:
                let text = try await transcribeGuardingTruncation(
                    samples: samples, models: models, language: resolvedLanguage)
                onProgress?(100, 100)

                // 03-2026 exposes no word timestamps or per-word confidence, so
                // `words` is intentionally empty. Meeting speaker-diarization
                // and word-level timing are word-driven, so a meeting
                // transcribed by 03-2026 degrades to a plain-text transcript
                // (same graceful path Nemotron already uses). The stored
                // variant stays the compute policy, as before the 2.0 models.
                return STTResult(
                    text: text,
                    words: [],
                    language: resolvedLanguage.rawValue,
                    engine: .cohere,
                    engineVariant: computePolicy.rawValue
                )
            case .transcribe2Nano, .transcribe2:
                let result = try await transcribeLongWithInferenceGate(
                    audio: samples, models: models, language: resolvedLanguage)
                onProgress?(100, 100)
                if result.cappedWindows > 0 {
                    logger.warning(
                        "cohere_capped_windows count=\(result.cappedWindows, privacy: .public) variant=\(self.modelVariant.rawValue, privacy: .public)"
                    )
                }
                if let alignmentError = result.alignmentError {
                    logger.notice(
                        "cohere_alignment_partial detail=\(alignmentError, privacy: .private)"
                    )
                }
                return STTResult(
                    text: result.text,
                    words: Self.timestampedWords(from: result),
                    language: resolvedLanguage.rawValue,
                    engine: .cohere,
                    engineVariant: modelVariant.telemetryVariantID(computePolicy: computePolicy)
                )
            }
        } catch {
            throw try Self.mapTranscriptionError(error)
        }
    }

    // MARK: - Truncation guard (chunk + stitch)

    /// Cohere's decoder KV cache is baked at `maxSeqLen` (108) positions, so a
    /// single pass can only emit ~98 output tokens — a dense utterance is
    /// silently cut mid-sentence, and the encoder itself can't see past 35 s.
    /// Fast path: one pass; if it neither overran the 35 s window nor hit the
    /// token cap (the overwhelmingly common case) it is returned untouched, with
    /// no added latency. Only when the audio is long OR the pass actually
    /// truncated do we fall back to safe-window chunk-and-stitch (Spokenly takes
    /// the same chunking approach for long input).
    private func transcribeGuardingTruncation(
        samples: [Float],
        models: CoherePipeline.LoadedModels,
        language: CohereAsrConfig.Language
    ) async throws -> String {
        // ~98: the decode-loop ceiling minus the fixed language prompt prefix.
        let outputCap = CohereAsrConfig.maxSeqLen - language.promptSequence.count

        if samples.count <= CohereAsrConfig.maxSamples {
            let result = try await transcribeWithInferenceGate(
                audio: samples, models: models, language: language)
            // Stopped on EOS before the ceiling → complete; return as-is.
            if result.tokenIds.count < outputCap - 1 {
                return result.text
            }
            logger.notice(
                "cohere_truncation_guard tokens=\(result.tokenIds.count, privacy: .public) cap=\(outputCap, privacy: .public) action=chunk"
            )
        }

        return try await chunkAndStitch(samples: samples, models: models, language: language)
    }

    /// Splits audio into overlapping windows short enough to stay under the
    /// ~98-token decode cap, transcribes each, and stitches on the duplicated
    /// overlap. Windows are ≤20 s (well under the cap for normal/fast speech);
    /// for a dense utterance that fit inside 35 s we shrink the window so it
    /// still splits into ≥2 chunks.
    private func chunkAndStitch(
        samples: [Float],
        models: CoherePipeline.LoadedModels,
        language: CohereAsrConfig.Language
    ) async throws -> String {
        let outputCap = CohereAsrConfig.maxSeqLen - language.promptSequence.count
        let sr = CohereAsrConfig.sampleRate
        let overlap = 4 * sr
        let maxWindow = 20 * sr
        let minWindow = 4 * sr
        // Audio that fit the encoder window but truncated is dense — shrink the
        // window so it still produces at least two chunks.
        let window =
            samples.count <= CohereAsrConfig.maxSamples
            ? min(maxWindow, max(8 * sr, samples.count * 3 / 5))
            : maxWindow
        return try await chunkAndStitch(
            samples: samples,
            models: models,
            language: language,
            outputCap: outputCap,
            window: window,
            overlap: overlap,
            minWindow: minWindow
        )
    }

    private func chunkAndStitch(
        samples: [Float],
        models: CoherePipeline.LoadedModels,
        language: CohereAsrConfig.Language,
        outputCap: Int,
        window: Int,
        overlap: Int,
        minWindow: Int
    ) async throws -> String {
        let sr = CohereAsrConfig.sampleRate
        let hop = max(sr, window - overlap)

        var merged = ""
        var start = 0
        // `hop` is at least `sr` (>= 1 s) and `samples` is a finite in-memory
        // buffer, so this loop always terminates — no chunk cap is needed. A
        // hard 64-chunk bound here previously truncated audio past ~17 min
        // (64 * 16 s hop), silently dropping the tail of long file transcripts.
        while start < samples.count {
            try Task.checkCancellation()
            let end = min(start + window, samples.count)
            let chunk = Array(samples[start..<end])
            let result = try await transcribeWithInferenceGate(
                audio: chunk, models: models, language: language)
            let text: String
            if result.tokenIds.count < outputCap - 1 {
                text = result.text
            } else if window > minWindow {
                let nextWindow = max(minWindow, window * 3 / 5)
                let nextOverlap = min(overlap, max(sr, nextWindow / 5))
                logger.notice(
                    "cohere_chunk_truncation_guard tokens=\(result.tokenIds.count, privacy: .public) cap=\(outputCap, privacy: .public) window=\(window, privacy: .public) action=rechunk next_window=\(nextWindow, privacy: .public)"
                )
                text = try await chunkAndStitch(
                    samples: chunk,
                    models: models,
                    language: language,
                    outputCap: outputCap,
                    window: nextWindow,
                    overlap: nextOverlap,
                    minWindow: minWindow
                )
            } else {
                logger.warning(
                    "cohere_chunk_truncation_guard tokens=\(result.tokenIds.count, privacy: .public) cap=\(outputCap, privacy: .public) window=\(window, privacy: .public) action=return_capped"
                )
                text = result.text
            }
            merged = merged.isEmpty ? text : Self.mergeOnOverlap(merged, text)
            if end >= samples.count { break }
            start += hop
        }
        return merged
    }

    private func transcribeWithInferenceGate(
        audio: [Float],
        models: CoherePipeline.LoadedModels,
        language: CohereAsrConfig.Language
    ) async throws -> CoherePipeline.TranscriptionResult {
        // Cohere's default compute policy uses the Neural Engine, and the `.all`
        // policy may still select ANE-backed Core ML kernels. Keep every
        // Cohere inference on the same process-wide gate as Parakeet, Nemotron,
        // Whisper, and diarization. The gate is a no-op on macOS 15+.
        //
        // Capture the pipeline actor in a local so the gate closure stays
        // value-isolated rather than `self`-isolated: Swift 6 region isolation
        // rejects sending a `self`-isolated closure across the gate. This
        // mirrors the Parakeet/Nemotron engines, which hand the gate a local
        // `manager` rather than touching `self` inside the closure.
        let pipeline = self.pipeline
        return try await ANEInferenceGate.shared.withExclusiveAccess {
            try await pipeline.transcribe(audio: audio, models: models, language: language)
        }
    }

    /// 2.0 path: FluidAudio's `transcribeLong` decodes audio of any length
    /// (one window up to 35 s, otherwise 35 s windows stitched at the longest
    /// common token run, or pause-aligned chunks for Japanese and Chinese) and
    /// keeps each window's word timings on the input's clock. The 256-slot v4
    /// decoder holds up to 251 output tokens per window, so MacParakeet's
    /// 108-slot truncation chunking is not needed; windows that still exhaust
    /// the budget are reported in `cappedWindows`.
    private func transcribeLongWithInferenceGate(
        audio: [Float],
        models: CoherePipeline.LoadedModels,
        language: CohereAsrConfig.Language
    ) async throws -> CoherePipeline.TranscriptionResult {
        let pipeline = self.pipeline
        return try await ANEInferenceGate.shared.withExclusiveAccess {
            try await pipeline.transcribeLong(audio: audio, models: models, language: language)
        }
    }

    /// Maps the 2.0 alignment output to MacParakeet words. `tokenTimings`
    /// carries the same words as `wordTimings` (with a leading `▁`) plus each
    /// word's mean CTC posterior, so it is preferred for confidence; without it
    /// the words get 0 ("no score"). Empty when the alignment head did not run.
    /// FluidAudio 0.18.7 reports a posterior of 0 for every word on the
    /// checkpoints tested so far; it is passed through unchanged.
    nonisolated static func timestampedWords(
        from result: CoherePipeline.TranscriptionResult
    ) -> [TimestampedWord] {
        if let tokenTimings = result.tokenTimings, !tokenTimings.isEmpty {
            return tokenTimings.compactMap { timing in
                let word = timing.token.hasPrefix("▁") ? String(timing.token.dropFirst()) : timing.token
                let trimmed = word.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                return TimestampedWord(
                    word: trimmed,
                    startMs: Self.milliseconds(timing.startTime),
                    endMs: Self.milliseconds(timing.endTime),
                    confidence: Double(timing.confidence)
                )
            }
        }
        // Word timings carry no score; 0 marks "no score", as for the
        // synthesized timings in `STTRuntime`.
        return (result.wordTimings ?? []).compactMap { timing in
            let trimmed = timing.word.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return TimestampedWord(
                word: trimmed,
                startMs: Self.milliseconds(timing.startTime),
                endMs: Self.milliseconds(timing.endTime),
                confidence: 0
            )
        }
    }

    private nonisolated static func milliseconds(_ seconds: TimeInterval) -> Int {
        max(0, Int((seconds * 1000).rounded()))
    }

    /// Joins two transcript fragments produced from overlapping audio windows by
    /// dropping duplicated text at the seam. Space-delimited languages use the
    /// word path; CJK fragments use a character path even when mixed with spaces
    /// so Japanese/Chinese chunks do not duplicate the seam with an inserted
    /// ASCII space. Whitespace-free Hangul uses the character path too; Korean
    /// with spaces stays on the word path.
    static func mergeOnOverlap(_ a: String, _ b: String, maxOverlap: Int = 30) -> String {
        // Only the tail of the accumulated transcript can overlap the next
        // chunk. Keep long-file stitching bounded instead of re-tokenizing the
        // whole transcript on every merge.
        let safeSuffixLength = max(maxOverlap * 40, 1000)
        if let splitIndex = a.index(a.endIndex, offsetBy: -safeSuffixLength, limitedBy: a.startIndex),
            splitIndex > a.startIndex
        {
            return String(a[..<splitIndex])
                + mergeOnOverlap(
                    String(a[splitIndex...]),
                    b,
                    maxOverlap: maxOverlap
                )
        }

        if shouldUseCharacterOverlap(a, b) {
            return mergeUnits(
                a: a.map(String.init),
                b: b.map(String.init),
                maxOverlap: maxOverlap * 3,
                separator: "",
                allowApproximateCharacterOverlap: !containsWhitespace(a) && !containsWhitespace(b)
            )
        }

        return mergeUnits(
            a: a.split(whereSeparator: { $0.isWhitespace }).map(String.init),
            b: b.split(whereSeparator: { $0.isWhitespace }).map(String.init),
            maxOverlap: maxOverlap,
            separator: " ",
            allowApproximateCharacterOverlap: false
        )
    }

    private static func mergeUnits(
        a: [String],
        b: [String],
        maxOverlap: Int,
        separator: String,
        allowApproximateCharacterOverlap: Bool
    ) -> String {
        guard !a.isEmpty else { return b.joined(separator: separator) }
        guard !b.isEmpty else { return a.joined(separator: separator) }

        let limit = min(maxOverlap, a.count, b.count)
        var bestK = 0
        var k = limit
        while k >= 1 {
            let aSuffix = Array(a.suffix(k))
            let bPrefix = Array(b.prefix(k))
            if overlapMatches(a: aSuffix, b: bPrefix)
                || (allowApproximateCharacterOverlap
                    && approximateCharacterOverlapMatches(a: aSuffix, b: bPrefix))
            {
                bestK = k
                break
            }
            k -= 1
        }

        var mergedA = a
        if bestK > 0,
            let lastA = mergedA.last,
            isTrailingPartial(unit: lastA, completedBy: b[bestK - 1])
        {
            mergedA[mergedA.count - 1] = b[bestK - 1]
        }
        return (mergedA + b.dropFirst(bestK)).joined(separator: separator)
    }

    private static func overlapMatches(a: [String], b: [String]) -> Bool {
        guard a.count == b.count else { return false }
        let strongOverlap = a.count >= 2
        var matchedLexicalUnit = false

        for index in a.indices {
            let aUnit = normalizedOverlapUnit(a[index])
            let bUnit = normalizedOverlapUnit(b[index])
            if aUnit == nil && bUnit == nil {
                continue
            }
            guard let aUnit, let bUnit else { return false }
            matchedLexicalUnit = true
            if aUnit == bUnit { continue }

            if strongOverlap, index == a.startIndex, isLeadingPartial(unit: bUnit, completedBy: aUnit) {
                continue
            }
            if strongOverlap, index == a.index(before: a.endIndex), isTrailingPartial(unit: aUnit, completedBy: bUnit) {
                continue
            }
            return false
        }
        return matchedLexicalUnit
    }

    private static func approximateCharacterOverlapMatches(a: [String], b: [String]) -> Bool {
        let rawA = a.joined()
        let rawB = b.joined()
        guard containsCJK(rawA) || containsCJK(rawB) || containsHangul(rawA) || containsHangul(rawB)
        else {
            return false
        }

        let aNormalized = normalizedOverlapSequence(a)
        let bNormalized = normalizedOverlapSequence(b)
        let minimumLength = min(aNormalized.count, bNormalized.count)
        guard minimumLength >= 8 else { return false }
        guard hasStableApproximateOverlapAnchor(aNormalized, bNormalized) else { return false }

        let aTrailingMarker = trailingNumberMarker(aNormalized)
        let bTrailingMarker = trailingNumberMarker(bNormalized)
        if aTrailingMarker != bTrailingMarker {
            return false
        }

        let maximumLength = max(aNormalized.count, bNormalized.count)
        let allowedDistance = max(2, Int((Double(maximumLength) * 0.25).rounded(.down)))
        return boundedEditDistance(aNormalized, bNormalized, maxDistance: allowedDistance) <= allowedDistance
    }

    private static func normalizedOverlapSequence(_ units: [String]) -> String {
        units.compactMap { normalizedOverlapUnit($0) }.joined()
    }

    private static func hasStableApproximateOverlapAnchor(_ a: String, _ b: String) -> Bool {
        if let aMarker = leadingNumberMarker(a), let bMarker = leadingNumberMarker(b) {
            return aMarker == bMarker
        }
        if leadingNumberMarker(a) != nil || leadingNumberMarker(b) != nil {
            return false
        }
        return commonPrefixLength(a, b) >= 3
    }

    private static func leadingNumberMarker(_ string: String) -> String? {
        var marker = ""
        for scalar in string.unicodeScalars {
            if CharacterSet.decimalDigits.contains(scalar) {
                marker.unicodeScalars.append(scalar)
            } else {
                break
            }
        }
        return marker.isEmpty ? nil : marker
    }

    private static func trailingNumberMarker(_ string: String) -> String? {
        var markerScalars: [UnicodeScalar] = []
        for scalar in string.unicodeScalars.reversed() {
            if CharacterSet.decimalDigits.contains(scalar) {
                markerScalars.append(scalar)
            } else {
                break
            }
        }
        guard !markerScalars.isEmpty else { return nil }
        return String(String.UnicodeScalarView(markerScalars.reversed()))
    }

    private static func commonPrefixLength(_ a: String, _ b: String) -> Int {
        var count = 0
        var aIndex = a.startIndex
        var bIndex = b.startIndex
        while aIndex < a.endIndex && bIndex < b.endIndex {
            guard a[aIndex] == b[bIndex] else { break }
            count += 1
            aIndex = a.index(after: aIndex)
            bIndex = b.index(after: bIndex)
        }
        return count
    }

    private static func boundedEditDistance(_ a: String, _ b: String, maxDistance: Int) -> Int {
        let aCharacters = Array(a)
        let bCharacters = Array(b)
        guard abs(aCharacters.count - bCharacters.count) <= maxDistance else {
            return maxDistance + 1
        }
        if aCharacters.isEmpty { return bCharacters.count }
        if bCharacters.isEmpty { return aCharacters.count }

        var previous = Array(0...bCharacters.count)
        var current = Array(repeating: 0, count: bCharacters.count + 1)

        for (aOffset, aCharacter) in aCharacters.enumerated() {
            current[0] = aOffset + 1
            var rowMinimum = current[0]

            for (bOffset, bCharacter) in bCharacters.enumerated() {
                let substitutionCost = aCharacter == bCharacter ? 0 : 1
                current[bOffset + 1] = min(
                    previous[bOffset + 1] + 1,
                    current[bOffset] + 1,
                    previous[bOffset] + substitutionCost
                )
                rowMinimum = min(rowMinimum, current[bOffset + 1])
            }

            if rowMinimum > maxDistance {
                return maxDistance + 1
            }
            swap(&previous, &current)
        }

        return previous[bCharacters.count]
    }

    private static func isLeadingPartial(unit: String, completedBy fullUnit: String) -> Bool {
        let minimumPartialLength = 2
        guard let unit = normalizedOverlapUnit(unit),
            let fullUnit = normalizedOverlapUnit(fullUnit)
        else { return false }
        return unit.count >= minimumPartialLength
            && fullUnit.count > unit.count
            && fullUnit.hasSuffix(unit)
    }

    private static func isTrailingPartial(unit: String, completedBy fullUnit: String) -> Bool {
        let minimumPartialLength = 2
        guard let unit = normalizedOverlapUnit(unit),
            let fullUnit = normalizedOverlapUnit(fullUnit)
        else { return false }
        return unit.count >= minimumPartialLength
            && fullUnit.count > unit.count
            && fullUnit.hasPrefix(unit)
    }

    private static let nonAlphanumerics = CharacterSet.alphanumerics.inverted

    private static func normalizedOverlapUnit(_ unit: String) -> String? {
        let normalized = unit.lowercased().trimmingCharacters(in: Self.nonAlphanumerics)
        return normalized.isEmpty ? nil : normalized
    }

    private static func shouldUseCharacterOverlap(_ a: String, _ b: String) -> Bool {
        if containsCJK(a) || containsCJK(b) {
            return true
        }
        return !containsWhitespace(a) && !containsWhitespace(b) && (containsHangul(a) || containsHangul(b))
    }

    private static func containsWhitespace(_ string: String) -> Bool {
        string.unicodeScalars.contains { CharacterSet.whitespacesAndNewlines.contains($0) }
    }

    private static func containsCJK(_ string: String) -> Bool {
        string.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x3040...0x309F,  // Hiragana
                0x30A0...0x30FF,  // Katakana
                0x3400...0x4DBF,  // CJK Unified Ideographs Extension A
                0x4E00...0x9FFF,  // CJK Unified Ideographs
                0xF900...0xFAFF,  // CJK Compatibility Ideographs
                0x20000...0x323AF:  // CJK Unified Ideographs Extensions B-H and supplement
                return true
            default:
                return false
            }
        }
    }

    private static func containsHangul(_ string: String) -> Bool {
        string.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0xAC00...0xD7AF:  // Hangul syllables
                return true
            default:
                return false
            }
        }
    }

    // MARK: - Lifecycle

    public func prepare(onProgress: (@Sendable (String) -> Void)? = nil) async throws {
        if models != nil { return }

        if let initializationTask {
            do {
                try await Self.awaitSharedInitializationTask(initializationTask)
            } catch {
                throw try Self.mapWarmUpError(error)
            }
            return
        }

        // `loadModels` clears `initializationTask` itself (via defer) when it
        // finishes. This task is shared by concurrent prepare() callers, so an
        // individual awaiter cancellation must not cancel shared work for other
        // waiters. Explicit lifecycle paths such as unload() still cancel it.
        let loadID = UUID()
        activeLoadID = loadID
        let task = Task { [loadID] in try await loadModels(loadID: loadID, onProgress: onProgress) }
        initializationTask = task

        do {
            try await Self.awaitSharedInitializationTask(task)
        } catch {
            throw try Self.mapWarmUpError(error)
        }
    }

    nonisolated static func awaitSharedInitializationTask(_ task: Task<Void, Error>) async throws {
        let awaiter = CancellationResponsiveTaskAwaiter()
        let waiter = Task {
            do {
                try await task.value
                awaiter.resume(with: .success(()))
            } catch {
                awaiter.resume(with: .failure(error))
            }
        }
        defer { waiter.cancel() }
        try await awaiter.wait()
    }

    public func unload() async {
        let task = initializationTask
        initializationTask = nil
        activeLoadID = nil
        // Dropping `LoadedModels` releases the encoder/decoder `MLModel`s.
        models = nil
        task?.cancel()
        _ = try? await task?.value
    }

    public func isReady() -> Bool {
        models != nil
    }

    private func loadModels(loadID: UUID, onProgress: (@Sendable (String) -> Void)?) async throws {
        // Clear the shared handle when this work finishes (success or failure),
        // from inside the task — not from a possibly-cancelled awaiting caller —
        // so concurrent prepare() calls coalesce onto this one task.
        defer {
            if activeLoadID == loadID {
                initializationTask = nil
                activeLoadID = nil
            }
        }
        try Task.checkCancellation()
        let dir = Self.defaultCacheRoot(for: modelVariant)
        try Self.requireModelCached(cacheRoot: dir, variant: modelVariant)
        try Task.checkCancellation()
        onProgress?("Loading \(modelVariant.modelName) with Core ML...")
        try Task.checkCancellation()
        // The 2.0 checkpoints also load their word-timestamp heads
        // (`wordTimestamps` defaults on; FluidAudio ignores it for 03-2026).
        // The heads are FP32 and stay on FluidAudio's default `.cpuAndGPU`.
        let loaded = try await CoherePipeline.loadModels(
            encoderDir: dir,
            decoderDir: dir,
            vocabDir: dir,
            model: modelVariant.fluidAudioModel,
            decoderVariant: modelVariant.decoderVariant,
            computeUnits: computePolicy.computeUnits
        )
        try Task.checkCancellation()
        // Warm-up inference: pay CoreML's one-time graph/weight specialization
        // now (at load / launch warm-up) instead of on the user's first
        // dictation. On the GPU path this is the heavy ~115s specialization; on
        // ANE it's ~2s. Runs on 1s of silence; the transcript is discarded.
        // After this returns successfully, every real utterance is warm (~0.4s
        // short / ~1.3s long on GPU). Non-cancellation warm-up failures are
        // logged and treated as non-fatal because the loaded models can still run
        // the first real transcription; cancellation still prevents readiness
        // from being published.
        onProgress?("Optimizing Cohere for this Mac...")
        try Task.checkCancellation()
        let warmUpSamples = [Float](repeating: 0, count: CohereAsrConfig.sampleRate)
        do {
            _ = try await transcribeWithInferenceGate(
                audio: warmUpSamples, models: loaded, language: defaultLanguage)
        } catch {
            if error is CancellationError { throw error }
            logger.error("cohere_warmup_failed error=\(error.localizedDescription, privacy: .public)")
        }
        try Task.checkCancellation()
        guard activeLoadID == loadID else { throw CancellationError() }
        self.models = loaded
        logger.notice(
            "cohere_model_prepare_complete variant=\(self.modelVariant.rawValue, privacy: .public) compute=\(self.computePolicy.rawValue, privacy: .public) word_timestamps=\(loaded.alignment != nil, privacy: .public)"
        )
        AudioCaptureDiagnostics.append(
            "cohere_model_prepare_complete variant=\(self.modelVariant.rawValue) compute=\(self.computePolicy.rawValue) word_timestamps=\(loaded.alignment != nil)"
        )
        onProgress?("Ready")
    }

    // MARK: - Model files

    /// `<Application Support>/FluidAudio/Models` — the base FluidAudio's
    /// download/load resolves against, shared with the Parakeet/Nemotron engines.
    nonisolated static func modelsBaseDirectory() -> URL {
        AppPaths.fluidAudioModelsDirURL
    }

    /// The variant's cache folder under the FluidAudio models base:
    /// `cohere-transcribe/q8` (03-2026), `cohere-transcribe-2.0-nano/q8` and
    /// `cohere-transcribe-2.0/f16`. `ModelHub.download` strips the repo's
    /// precision subPath prefix but `Repo.folderName` re-adds it, so the
    /// encoder, decoder, vocab (and for 2.0 the alignment head and tokenizer)
    /// all land in this single directory, which is what
    /// `CoherePipeline.loadModels` expects.
    public nonisolated static func defaultCacheRoot(
        for variant: CohereModelVariant = SpeechEnginePreference.defaultCohereModelVariant
    ) -> URL {
        modelsBaseDirectory()
            .appendingPathComponent(variant.repo.folderName, isDirectory: true)
    }

    public nonisolated static func isModelCached(
        variant: CohereModelVariant = SpeechEnginePreference.defaultCohereModelVariant
    ) -> Bool {
        isModelCached(cacheRoot: defaultCacheRoot(for: variant), variant: variant)
    }

    /// Whether any Cohere checkpoint is downloaded.
    public nonisolated static func isAnyModelCached() -> Bool {
        CohereModelVariant.allCases.contains { isModelCached(variant: $0) }
    }

    public nonisolated static func hasModelCacheDirectory(
        variant: CohereModelVariant = SpeechEnginePreference.defaultCohereModelVariant
    ) -> Bool {
        hasModelCacheDirectory(cacheRoot: defaultCacheRoot(for: variant))
    }

    /// Cached only when every file `CoherePipeline.loadModels` reads for the
    /// variant is present (``CohereModelVariant/requiredCacheFiles``).
    nonisolated static func isModelCached(
        cacheRoot: URL,
        variant: CohereModelVariant = SpeechEnginePreference.defaultCohereModelVariant
    ) -> Bool {
        let fileManager = FileManager.default
        return variant.requiredCacheFiles.allSatisfy { name in
            fileManager.fileExists(atPath: cacheRoot.appendingPathComponent(name).path)
        }
    }

    nonisolated static func hasModelCacheDirectory(cacheRoot: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: cacheRoot.path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    nonisolated static func requireModelCached(
        cacheRoot: URL? = nil,
        variant: CohereModelVariant = SpeechEnginePreference.defaultCohereModelVariant
    ) throws {
        guard isModelCached(cacheRoot: cacheRoot ?? defaultCacheRoot(for: variant), variant: variant) else {
            throw missingModelError(variant: variant)
        }
    }

    private nonisolated static func missingModelError(variant: CohereModelVariant) -> STTError {
        .engineStartFailed(
            "\(variant.modelName) is not downloaded. Run `macparakeet-cli models download \(variant.cliModelID)` first."
        )
    }

    /// Pre-fetches the variant to its cache without loading it. A cached model
    /// is a cheap no-op, mirroring `NemotronEnglishEngine.downloadModel`.
    @discardableResult
    public nonisolated static func downloadModel(
        variant: CohereModelVariant = SpeechEnginePreference.defaultCohereModelVariant,
        onProgress: (@Sendable (String) -> Void)? = nil
    ) async throws -> URL {
        let cacheRoot = defaultCacheRoot(for: variant)
        guard !isModelCached(cacheRoot: cacheRoot, variant: variant) else { return cacheRoot }
        onProgress?("Preparing Cohere model download...")
        let progressHandler = makeDownloadProgressHandler(onProgress)
        try await ModelHub.download(
            variant.repo,
            to: modelsBaseDirectory(),
            variant: variant.downloadVariant,
            progressHandler: progressHandler
        )
        return cacheRoot
    }

    @discardableResult
    public nonisolated static func deleteModel(
        variant: CohereModelVariant = SpeechEnginePreference.defaultCohereModelVariant
    ) -> Bool {
        deleteModel(cacheRoot: defaultCacheRoot(for: variant))
    }

    @discardableResult
    nonisolated static func deleteModel(cacheRoot: URL) -> Bool {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: cacheRoot.path) else { return false }
        do {
            try fileManager.removeItem(at: cacheRoot)
        } catch {
            return false
        }
        // Prune the now-empty family parent (`cohere-transcribe`,
        // `cohere-transcribe-2.0-nano`, …) if nothing else uses it.
        removeIfEmpty(cacheRoot.deletingLastPathComponent(), fileManager: fileManager)
        return !fileManager.fileExists(atPath: cacheRoot.path)
    }

    /// Removes every Cohere checkpoint's family folder (used by "clear model
    /// cache"). Returns whether anything was removed.
    @discardableResult
    nonisolated static func deleteAllModels() -> Bool {
        var removed = false
        for variant in CohereModelVariant.allCases {
            let family = defaultCacheRoot(for: variant).deletingLastPathComponent()
            if deleteModel(cacheRoot: family) { removed = true }
        }
        return removed
    }

    private nonisolated static func removeIfEmpty(_ directory: URL, fileManager: FileManager) {
        guard let children = try? fileManager.contentsOfDirectory(atPath: directory.path) else { return }
        guard children.allSatisfy(isFinderMetadataFile) else { return }
        try? fileManager.removeItem(at: directory)
    }

    private nonisolated static func isFinderMetadataFile(_ name: String) -> Bool {
        name == ".DS_Store" || name == ".localized" || name == "Icon\r"
    }

    // MARK: - Helpers

    /// Maps a BCP-47-ish language hint to a Cohere-supported language, falling
    /// back to `nil` (caller substitutes its default) for unknown/empty input.
    static func cohereLanguage(_ code: String?) -> CohereAsrConfig.Language? {
        // Reuse the canonical normalizer (folds to a lowercased primary subtag,
        // rejects "auto"/empty/non-letter) so language handling stays consistent.
        guard let normalized = SpeechEnginePreference.normalizeCohereLanguage(code) else { return nil }
        return CohereAsrConfig.Language(rawValue: normalized)
    }

    private nonisolated static func makeDownloadProgressHandler(
        _ onProgress: (@Sendable (String) -> Void)?
    ) -> ProgressHandler? {
        guard let onProgress else { return nil }
        let clock = ContinuousClock()
        let lastProgressUpdate = OSAllocatedUnfairLock(initialState: clock.now - .seconds(1))
        let lastProgressMessage = OSAllocatedUnfairLock(initialState: "")
        return { progress in
            guard let message = Self.progressMessage(from: progress) else { return }
            let now = clock.now
            let shouldEmit = lastProgressUpdate.withLock { lastUpdate in
                guard lastUpdate.duration(to: now) >= .milliseconds(250) else { return false }
                lastUpdate = now
                return true
            }
            guard shouldEmit else { return }

            let isNewMessage = lastProgressMessage.withLock { lastMessage in
                guard lastMessage != message else { return false }
                lastMessage = message
                return true
            }
            guard isNewMessage else { return }

            onProgress(message)
        }
    }

    private nonisolated static func progressMessage(from progress: DownloadProgress) -> String? {
        switch progress.phase {
        case .listing:
            return "Preparing Cohere model download..."
        case .downloading(let completedFiles, let totalFiles):
            guard totalFiles > 0 else { return nil }
            let percent = max(0, min(100, Int(progress.fractionCompleted * 100.0)))
            return "Downloading Cohere model... \(percent)% (\(completedFiles)/\(totalFiles))"
        case .compiling:
            return "Compiling Cohere model..."
        }
    }

    private nonisolated static func mapWarmUpError(_ error: Error) throws -> STTError {
        if error is CancellationError { throw error }
        if let mapped = mapCommonError(error) { return mapped }
        return .engineStartFailed(error.localizedDescription)
    }

    private nonisolated static func mapTranscriptionError(_ error: Error) throws -> STTError {
        if error is CancellationError { throw error }
        if let mapped = mapCommonError(error) { return mapped }
        return .transcriptionFailed(error.localizedDescription)
    }

    private nonisolated static func mapCommonError(_ error: Error) -> STTError? {
        if let sttError = error as? STTError {
            return sttError
        }
        if let cohereError = error as? CohereAsrError {
            switch cohereError {
            case .modelNotFound:
                return .modelNotLoaded
            case .invalidInput(let message):
                return .transcriptionFailed(message)
            case .encodingFailed(let message), .decodingFailed(let message), .generationFailed(let message):
                return .transcriptionFailed(message)
            }
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .timedOut,
                .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
                return .modelDownloadFailed
            default:
                return .engineStartFailed(urlError.localizedDescription)
            }
        }
        return nil
    }
}
