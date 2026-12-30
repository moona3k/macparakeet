import Foundation

public enum SpeechEnginePreference: String, CaseIterable, Codable, Sendable {
    case parakeet
    case nemotron
    case whisper
    /// Cohere Transcribe (03-2026) via FluidAudio's `CoherePipeline`, on-device
    /// Core ML. A batch, dictation-oriented engine (no live partials, no word
    /// timestamps); see ``CohereTranscribeEngine``.
    case cohere

    public static let defaultsKey = "speechRecognitionEngine"
    /// Optional final engine for file/media transcription and newly started
    /// meetings after recording stops.
    ///
    /// This is intentionally separate from ``defaultsKey``, which remains the
    /// live-speech engine. When this key has never been written we inherit the
    /// live choice so upgrades preserve the pre-split behavior.
    public static let transcriptionDefaultsKey = "transcriptionSpeechRecognitionEngine"
    private static let materializedFinalOverrideMigrationKey =
        "didMigrateMaterializedFinalTranscriptionOverride"
    public static let parakeetModelVariantKey = "parakeetModelVariant"
    public static let nemotronModelVariantKey = "nemotronModelVariant"
    public static let nemotronDefaultLanguageKey = "nemotronDefaultLanguage"
    public static let whisperDefaultLanguageKey = "whisperDefaultLanguage"
    public static let whisperModelVariantKey = "whisperModelVariant"
    /// Cohere has no auto language detection — the user picks one of its 14
    /// supported languages (default English). Stored as a primary subtag ("en",
    /// "fr", …); the engine maps it to `CohereAsrConfig.Language`.
    public static let cohereDefaultLanguageKey = "cohereDefaultLanguage"
    public static let cohereModelVariantKey = "cohereModelVariant"

    /// New users stay on the `v3` build for the default local coverage lane.
    /// `v2` (English-only) is surfaced as a clearly-labeled opt-in.
    public static let defaultParakeetModelVariant: ParakeetModelVariant = .v3

    /// Variants whose one-time CoreML compile/ANE specialization has already
    /// completed on this Mac. The first load of a Whisper variant pays a
    /// multi-minute optimize (`WhisperKitConfig(load: true)`); subsequent loads
    /// reuse the on-disk compiled artifacts and are fast. We persist which
    /// variants are warm so the UI can distinguish a cold first switch
    /// ("Setup needed", minutes) from a warm one ("Downloaded", seconds).
    public static let whisperOptimizedVariantsKey = "whisperOptimizedVariants"

    public static let defaultWhisperModelVariant = WhisperModelVariant.largeV3Turbo632MB.rawValue
    public static let defaultNemotronModelVariant: NemotronModelVariant = .multilingual1120
    /// 03-2026 stays the default so existing Cohere users keep their download
    /// and output; the 2.0 checkpoints are opt-in.
    public static let defaultCohereModelVariant: CohereModelVariant = .march2026

    public var displayName: String {
        switch self {
        case .parakeet:
            "Parakeet"
        case .nemotron:
            "Nemotron"
        case .whisper:
            "Whisper"
        case .cohere:
            "Cohere"
        }
    }

    public var alternative: SpeechEnginePreference {
        switch self {
        case .parakeet:
            .whisper
        case .nemotron:
            .whisper
        case .whisper:
            .parakeet
        case .cohere:
            .parakeet
        }
    }

    public static func current(defaults: UserDefaults = .standard) -> SpeechEnginePreference {
        guard let rawValue = defaults.string(forKey: defaultsKey),
              let preference = SpeechEnginePreference(rawValue: rawValue) else {
            return .parakeet
        }
        return preference
    }

    public func save(to defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.defaultsKey)
    }

    /// Engine for latency-sensitive speech: dictation and meeting live preview.
    /// Kept as a semantic alias for ``current(defaults:)`` so existing callers
    /// and persisted defaults remain source- and data-compatible.
    public static func liveSpeech(defaults: UserDefaults = .standard) -> SpeechEnginePreference {
        current(defaults: defaults)
    }

    public static func transcription(defaults: UserDefaults = .standard) -> SpeechEnginePreference {
        guard let rawValue = defaults.string(forKey: transcriptionDefaultsKey),
            let preference = SpeechEnginePreference(rawValue: rawValue)
        else {
            return current(defaults: defaults)
        }
        return preference
    }

    /// Engine for authoritative post-meeting and file/media transcription.
    /// Without an explicit override this follows the live-speech engine.
    public static func finalTranscription(
        defaults: UserDefaults = .standard
    ) -> SpeechEnginePreference {
        transcription(defaults: defaults)
    }

    /// Key presence is the durable override signal. An explicit override equal
    /// to the current live engine remains enabled so a later live-engine change
    /// does not silently move the final route.
    public static func hasFinalTranscriptionOverride(
        defaults: UserDefaults = .standard
    ) -> Bool {
        guard let rawValue = defaults.string(forKey: transcriptionDefaultsKey) else {
            return false
        }
        return SpeechEnginePreference(rawValue: rawValue) != nil
    }

    /// Saves an explicit final route, or clears it to restore inheritance from
    /// live speech. Model-download validation remains the Settings owner's job.
    public static func saveFinalTranscriptionOverride(
        _ preference: SpeechEnginePreference?,
        defaults: UserDefaults = .standard
    ) {
        guard let preference else {
            defaults.removeObject(forKey: transcriptionDefaultsKey)
            return
        }
        preference.saveForTranscriptions(to: defaults)
    }

    /// Repairs the brief pre-live/final Settings behavior that wrote an
    /// inherited value into the second key merely by opening Settings. Before
    /// this migration, an equal-valued key could not express independent user
    /// intent, so removing it preserves the old behavior. The completion flag
    /// ensures a deliberate equal-valued override created afterward survives.
    public static func migrateMaterializedFinalTranscriptionOverrideIfNeeded(
        defaults: UserDefaults = .standard
    ) {
        guard !defaults.bool(forKey: materializedFinalOverrideMigrationKey) else { return }
        defer { defaults.set(true, forKey: materializedFinalOverrideMigrationKey) }

        guard let rawValue = defaults.string(forKey: transcriptionDefaultsKey),
            let persistedFinal = SpeechEnginePreference(rawValue: rawValue),
            persistedFinal == liveSpeech(defaults: defaults)
        else {
            return
        }
        defaults.removeObject(forKey: transcriptionDefaultsKey)
    }

    public func saveForTranscriptions(to defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.transcriptionDefaultsKey)
    }

    public static func whisperDefaultLanguage(defaults: UserDefaults = .standard) -> String? {
        normalizeLanguage(defaults.string(forKey: whisperDefaultLanguageKey))
    }

    public static func saveWhisperDefaultLanguage(_ language: String?, defaults: UserDefaults = .standard) {
        guard let normalized = normalizeLanguage(language) else {
            defaults.removeObject(forKey: whisperDefaultLanguageKey)
            return
        }
        defaults.set(normalized, forKey: whisperDefaultLanguageKey)
    }

    /// The persisted Cohere dictation language, as a primary subtag ("en",
    /// "fr", …). `nil` means none chosen yet → the engine defaults to English.
    public static func cohereDefaultLanguage(defaults: UserDefaults = .standard) -> String? {
        normalizeCohereLanguage(defaults.string(forKey: cohereDefaultLanguageKey))
    }

    public static func saveCohereDefaultLanguage(_ language: String?, defaults: UserDefaults = .standard) {
        guard let normalized = normalizeCohereLanguage(language) else {
            defaults.removeObject(forKey: cohereDefaultLanguageKey)
            return
        }
        defaults.set(normalized, forKey: cohereDefaultLanguageKey)
    }

    /// Cohere language codes are simple supported primary subtags ("en", "zh").
    /// Fold any BCP-47-ish input down to its lowercased primary subtag and drop
    /// unsupported values so manual defaults edits cannot leak stale picker
    /// state into the runtime.
    public static func normalizeCohereLanguage(_ language: String?) -> String? {
        guard let language else { return nil }
        let trimmed = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty, trimmed != "auto" else { return nil }
        let primary = trimmed.replacingOccurrences(of: "_", with: "-")
            .split(separator: "-").first.map(String.init) ?? trimmed
        guard primary.allSatisfy(\.isLetter) else { return nil }
        // `supportedLanguages` (from `CohereAsrConfig.Language`) is the sole
        // authority for valid codes. Don't pre-filter on subtag length: a future
        // ISO 639-2/3 entry (e.g. a 3-letter `yue`) would otherwise be dropped
        // before this membership check ever runs.
        guard CohereTranscribeEngine.supportedLanguages.contains(where: { $0.code == primary }) else {
            return nil
        }
        return primary
    }

    public static func nemotronDefaultLanguage(defaults: UserDefaults = .standard) -> String? {
        normalizeNemotronLanguage(defaults.string(forKey: nemotronDefaultLanguageKey))
    }

    public static func saveNemotronDefaultLanguage(_ language: String?, defaults: UserDefaults = .standard) {
        guard let normalized = normalizeNemotronLanguage(language) else {
            defaults.removeObject(forKey: nemotronDefaultLanguageKey)
            return
        }
        defaults.set(normalized, forKey: nemotronDefaultLanguageKey)
    }

    public static func whisperModelVariant(defaults: UserDefaults = .standard) -> String {
        let stored = defaults.string(forKey: whisperModelVariantKey)
        return normalizeModelVariant(stored) ?? defaultWhisperModelVariant
    }

    public static func saveWhisperModelVariant(_ variant: String?, defaults: UserDefaults = .standard) {
        guard let normalized = normalizeModelVariant(variant) else {
            defaults.removeObject(forKey: whisperModelVariantKey)
            return
        }
        defaults.set(normalized, forKey: whisperModelVariantKey)
    }

    /// The persisted Cohere Transcribe checkpoint. Backed by a validated enum
    /// so the stored value can never drift to an unsupported checkpoint. With
    /// nothing stored it resolves to `defaultCohereModelVariant(physicalMemoryBytes:)`.
    public static func cohereModelVariant(
        defaults: UserDefaults = .standard,
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) -> CohereModelVariant {
        guard let raw = defaults.string(forKey: cohereModelVariantKey),
              let variant = CohereModelVariant(rawValue: raw) else {
            return defaultCohereModelVariant(physicalMemoryBytes: physicalMemoryBytes)
        }
        return variant
    }

    /// 03-2026 on Macs that meet its memory floor, so every Mac that could
    /// already run Cohere keeps the same checkpoint. Below that floor Cohere
    /// was unavailable, so those Macs start on 2.0 Nano, the only checkpoint
    /// that fits.
    public static func defaultCohereModelVariant(physicalMemoryBytes: UInt64) -> CohereModelVariant {
        let floor = SpeechEngineCapabilityRegistry.cohereMinimumMemoryBytes(for: defaultCohereModelVariant)
        return physicalMemoryBytes >= floor ? defaultCohereModelVariant : .transcribe2Nano
    }

    public static func saveCohereModelVariant(_ variant: CohereModelVariant, defaults: UserDefaults = .standard) {
        defaults.set(variant.rawValue, forKey: cohereModelVariantKey)
    }

    /// The persisted Parakeet model variant, defaulting to multilingual `v3`.
    /// Backed by a validated enum so the stored value can never drift to an
    /// unsupported model id.
    public static func parakeetModelVariant(defaults: UserDefaults = .standard) -> ParakeetModelVariant {
        guard let raw = defaults.string(forKey: parakeetModelVariantKey),
              let variant = ParakeetModelVariant(rawValue: raw) else {
            return defaultParakeetModelVariant
        }
        return variant
    }

    public static func saveParakeetModelVariant(_ variant: ParakeetModelVariant, defaults: UserDefaults = .standard) {
        defaults.set(variant.rawValue, forKey: parakeetModelVariantKey)
    }

    /// The persisted Nemotron build, defaulting to the multilingual `1120ms`
    /// tier. Backed by a validated enum so the stored value can never drift to
    /// an unsupported model id.
    public static func nemotronModelVariant(defaults: UserDefaults = .standard) -> NemotronModelVariant {
        guard let raw = defaults.string(forKey: nemotronModelVariantKey),
              let variant = NemotronModelVariant(rawValue: raw) else {
            return defaultNemotronModelVariant
        }
        return variant
    }

    public static func saveNemotronModelVariant(_ variant: NemotronModelVariant, defaults: UserDefaults = .standard) {
        defaults.set(variant.rawValue, forKey: nemotronModelVariantKey)
    }

    /// Whether `variant` has already paid its one-time on-device optimize, so
    /// the next load will be fast. Compares on the normalized variant id.
    public static func hasOptimizedWhisper(variant: String, defaults: UserDefaults = .standard) -> Bool {
        guard let normalized = normalizeModelVariant(variant) else { return false }
        let optimized = defaults.stringArray(forKey: whisperOptimizedVariantsKey) ?? []
        return optimized.contains(normalized)
    }

    public static func isColdSwitch(to preference: SpeechEnginePreference, defaults: UserDefaults = .standard) -> Bool {
        guard preference == .whisper else { return false }
        return !hasOptimizedWhisper(variant: whisperModelVariant(defaults: defaults), defaults: defaults)
    }

    /// Records that `variant` finished its one-time optimize on this Mac.
    /// Idempotent; call after a successful `WhisperEngine.prepare()`.
    public static func markWhisperOptimized(variant: String, defaults: UserDefaults = .standard) {
        guard let normalized = normalizeModelVariant(variant) else { return }
        var optimized = defaults.stringArray(forKey: whisperOptimizedVariantsKey) ?? []
        guard !optimized.contains(normalized) else { return }
        optimized.append(normalized)
        defaults.set(optimized, forKey: whisperOptimizedVariantsKey)
    }

    /// Forgets that `variant` was optimized. Call after deleting the model from
    /// disk so a later re-download honestly reports the cold "first switch takes
    /// a few minutes" state instead of promising an instant load. Idempotent.
    public static func clearWhisperOptimized(variant: String, defaults: UserDefaults = .standard) {
        guard let normalized = normalizeModelVariant(variant) else { return }
        let optimized = defaults.stringArray(forKey: whisperOptimizedVariantsKey) ?? []
        guard optimized.contains(normalized) else { return }
        let remaining = optimized.filter { $0 != normalized }
        if remaining.isEmpty {
            defaults.removeObject(forKey: whisperOptimizedVariantsKey)
        } else {
            defaults.set(remaining, forKey: whisperOptimizedVariantsKey)
        }
    }

    public static func normalizeLanguage(_ language: String?) -> String? {
        WhisperLanguageCatalog.canonicalCode(for: language)
    }

    public static func normalizeKnownLanguage(_ language: String?) -> String? {
        guard let normalized = normalizeLanguage(language),
              WhisperLanguageCatalog.language(forCode: normalized) != nil else {
            return nil
        }
        return normalized
    }

    public static func normalizeNemotronLanguage(_ language: String?) -> String? {
        guard let language else { return nil }
        let trimmed = language.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.lowercased() != "auto" else { return nil }
        let parts = trimmed.replacingOccurrences(of: "_", with: "-").split(separator: "-").map(String.init)
        guard let primary = parts.first,
              (2...3).contains(primary.count),
              primary.allSatisfy(\.isLetter) else {
            return nil
        }

        var canonicalParts = [primary.lowercased()]
        var index = 1
        if parts.indices.contains(index),
           parts[index].count == 4,
           parts[index].allSatisfy(\.isLetter) {
            let script = parts[index].lowercased()
            canonicalParts.append(script.prefix(1).uppercased() + String(script.dropFirst()))
            index += 1
        }
        if parts.indices.contains(index) {
            let region = parts[index]
            if region.count == 2, region.allSatisfy(\.isLetter) {
                canonicalParts.append(region.uppercased())
                index += 1
            } else if region.count == 3, region.allSatisfy(\.isNumber) {
                canonicalParts.append(region)
                index += 1
            } else {
                return nil
            }
        }
        guard index == parts.count else { return nil }
        return canonicalParts.joined(separator: "-")
    }

    public static func normalizeModelVariant(_ variant: String?) -> String? {
        WhisperModelVariant.normalize(variant)?.rawValue
    }

    /// Whisper "turbo" variants ship with both hyphen and underscore spellings
    /// (`large-v3-turbo`, `large-v3_turbo`). Fold them to the underscore form so
    /// one model resolves to a single id everywhere — on-disk folder lookup, the
    /// stored preference, and optimized-flag tracking — instead of the mark-side
    /// (engine) and query-side (UI) ids drifting apart.
    fileprivate static func canonicalizeTurboSuffix(_ variant: String) -> String {
        if variant.hasSuffix("-turbo") {
            return String(variant.dropLast("-turbo".count)) + "_turbo"
        }
        if variant.contains("-turbo_") {
            return variant.replacingOccurrences(of: "-turbo_", with: "_turbo_")
        }
        if variant.contains("-turbo-") {
            return variant.replacingOccurrences(of: "-turbo-", with: "_turbo_")
        }
        return variant
    }

    /// Maps an internal Whisper variant id to a short, user-friendly label.
    /// Falls back to the raw variant if the shape is unrecognized so unknown
    /// future variants degrade to something readable rather than empty.
    public static func friendlyVariantName(_ rawVariant: String) -> String {
        let normalized = normalizeModelVariant(rawVariant) ?? rawVariant
        let lowered = normalized.lowercased()

        let sizeOrder: [(token: String, label: String)] = [
            ("large-v3", "Large v3"),
            ("large-v2", "Large v2"),
            ("large", "Large"),
            ("medium", "Medium"),
            ("small", "Small"),
            ("base", "Base"),
            ("tiny", "Tiny")
        ]
        let size = sizeOrder.first { variantPrefixMatches(lowered, token: $0.token) }?.label

        let isTurbo = lowered.contains("turbo")

        if let size {
            return isTurbo ? "\(size) Turbo" : size
        }
        return rawVariant
    }

    private static func variantPrefixMatches(_ normalized: String, token: String) -> Bool {
        guard normalized.hasPrefix(token) else { return false }
        let remainder = normalized.dropFirst(token.count)
        guard let separator = remainder.first else { return true }
        guard separator == "-" || separator == "_" || separator == "." else { return false }

        if !token.contains("-v"), separator == "-" {
            let suffix = remainder.dropFirst()
            if suffix.first == "v",
               suffix.dropFirst().first?.isNumber == true {
                return false
            }
        }

        return true
    }
}

/// The closed set of WhisperKit models surfaced by MacParakeet.
///
/// Keep this list as the single source of truth for persisted Whisper variant
/// validation, CLI model ids, Settings copy, and the STT capability registry.
public enum WhisperModelVariant: String, CaseIterable, Codable, Sendable {
    case largeV3Turbo632MB = "large-v3-v20240930_turbo_632MB"

    public var displayName: String {
        switch self {
        case .largeV3Turbo632MB:
            "Large v3 Turbo"
        }
    }

    public var modelName: String {
        switch self {
        case .largeV3Turbo632MB:
            "Whisper Large v3 Turbo"
        }
    }

    public var approximateDownloadSize: String {
        switch self {
        case .largeV3Turbo632MB:
            "632 MB"
        }
    }

    public var modelID: String {
        "whisper-\(rawValue.replacingOccurrences(of: "_turbo_", with: "-turbo-").replacingOccurrences(of: "_", with: "-"))"
    }

    public static func normalize(_ variant: String?) -> WhisperModelVariant? {
        guard let variant else { return nil }
        let trimmed = variant.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let lowered = trimmed.lowercased()
        let withoutPrefix = lowered.hasPrefix("whisper-")
            ? String(lowered.dropFirst("whisper-".count))
            : lowered
        let canonical = SpeechEnginePreference.canonicalizeTurboSuffix(withoutPrefix)
        return allCases.first {
            $0.rawValue.caseInsensitiveCompare(canonical) == .orderedSame
                || $0.modelID.caseInsensitiveCompare(trimmed) == .orderedSame
        }
    }
}

/// Which Parakeet build powers on-device transcription.
///
/// FluidAudio ships two peer Parakeet TDT 0.6B bundles plus the newer Parakeet
/// Unified build. `v3` is multilingual (English + 24 other European languages)
/// and is the default; `v2` is an English-only TDT build that runs a touch
/// faster on English and — crucially — cannot mis-detect English speech as
/// another language, which `v3`'s auto-detection occasionally does (issues
/// #311, #398). `unified` is English-only NVIDIA Parakeet Unified EN 0.6B,
/// a *different* runtime (its own CoreML chain, no `AsrModelVersion`) with
/// strong English readability plus punctuation/capitalization (issue #520).
///
/// The FluidAudio `AsrModelVersion` bridge lives in the STT layer
/// (`ParakeetModelVariant+ASR.swift`) so this preference type stays
/// Foundation-only and decoupled from CoreML. `unified` has no `AsrModelVersion`
/// — see ``usesUnifiedEngine``.
public enum ParakeetModelVariant: String, CaseIterable, Codable, Sendable {
    case v3
    case v2
    /// Optional Oruk adaptation, loaded explicitly from its own pinned Core ML archive.
    case orukeet
    /// NVIDIA Parakeet Unified EN 0.6B (`parakeet-unified-en-0.6b`). English-only
    /// Unified-FastConformer-RNNT — a *different* FluidAudio runtime from the TDT
    /// v2/v3 builds (its own preprocessor/encoder/decoder chain, no
    /// `AsrModelVersion`), so it is routed to ``ParakeetUnifiedEngine`` instead
    /// of the shared `AsrManager`. It adds punctuation/capitalization and
    /// token-derived word timings through FluidAudio's streaming manager.
    case unified

    /// Short label for the variant's language posture.
    public var displayName: String {
        switch self {
        case .v3: "Multilingual"
        case .v2: "English only"
        case .unified: "English (Unified)"
        case .orukeet: "Orukeet (preview)"
        }
    }

    /// Marketing-grade model identifier (Local Models row, `models list`).
    public var modelName: String {
        switch self {
        case .v3: "Parakeet TDT 0.6B v3"
        case .v2: "Parakeet TDT 0.6B v2"
        case .unified: "Parakeet Unified 0.6B"
        case .orukeet: "Orukeet"
        }
    }

    /// One-line description of what the variant is best for.
    public var coverageSummary: String {
        switch self {
        case .v3:
            "Fast local default for English and supported European languages. Includes word timestamps."
        case .v2:
            "English-only option for stable meetings and exports. Includes word timestamps."
        case .unified:
            "Readable English with live preview. Includes word timestamps for exports."
        case .orukeet:
            "Oruk's Parakeet v3 adaptation for 25 languages. Local Core ML preview, licensed CC BY-SA 4.0."
        }
    }

    /// Approximate on-disk download footprint. The TDT builds land near ~465 MB
    /// (v3 int8 encoder ≈ 461 MB measured; v2 ≈ 465 MB); Unified's int8
    /// streaming bundle is roughly in the same tier. Kept deliberately rounded
    /// so the copy doesn't read as falsely precise.
    public var approximateDownloadSize: String {
        switch self {
        case .v3, .v2: "~465 MB"
        case .unified: "~565 MB"
        case .orukeet: "445 MiB"
        }
    }

    public var isEnglishOnly: Bool { self == .v2 || self == .unified }

    /// Whether this variant is served by ``ParakeetUnifiedEngine`` (its own
    /// FluidAudio runtime) rather than the shared TDT `AsrManager`. The STT
    /// runtime branches on this before touching the `AsrModelVersion`-keyed
    /// path; it is the single predicate every TDT-only site guards on.
    public var usesUnifiedEngine: Bool { self == .unified }

    public var alternative: ParakeetModelVariant {
        switch self {
        case .v3: .v2
        case .v2: .v3
        case .unified: .v2
        case .orukeet: .v3
        }
    }
}

/// The Nemotron CoreML builds surfaced by MacParakeet.
///
/// FluidAudio exposes several chunk-size tiers per Nemotron family. MacParakeet
/// surfaces the 1120 ms tier of each because it keeps the Beta product surface
/// simple while preserving the balanced quality/latency posture expected for
/// dictation, meetings, and file transcription. The multilingual build is the
/// Nemotron 3.5 model; the English build is the smaller English-only
/// Nemotron Speech Streaming EN 0.6B model
/// (research: `docs/research/stt-models-and-voice-personalization-2026-06.md` §2.1).
public enum NemotronModelVariant: String, CaseIterable, Codable, Sendable {
    case multilingual1120 = "multilingual-1120ms"
    case english1120 = "english-1120ms"

    public var displayName: String {
        switch self {
        case .multilingual1120:
            "Multilingual Beta"
        case .english1120:
            "English Beta"
        }
    }

    public var modelName: String {
        switch self {
        case .multilingual1120:
            "Nemotron 3.5 ASR Streaming 0.6B"
        case .english1120:
            "Nemotron Speech Streaming EN 0.6B"
        }
    }

    public var coverageSummary: String {
        switch self {
        case .multilingual1120:
            "Beta multilingual live preview. Broader coverage, quality varies by language."
        case .english1120:
            "Beta English live preview. Quality is still being validated."
        }
    }

    public var approximateDownloadSize: String {
        switch self {
        case .multilingual1120:
            "~1.5 GB"
        case .english1120:
            "~600 MB"
        }
    }

    public var chunkMilliseconds: Int {
        switch self {
        case .multilingual1120, .english1120:
            1120
        }
    }

    public var isEnglishOnly: Bool { self == .english1120 }

    public var alternative: NemotronModelVariant {
        switch self {
        case .multilingual1120: .english1120
        case .english1120: .multilingual1120
        }
    }
}

/// The Cohere Transcribe checkpoints surfaced by MacParakeet.
///
/// All three run on FluidAudio's `CoherePipeline` and share the 35 s encoder
/// window, the 16,384-token vocabulary and the same 14 languages. 03-2026 is
/// the original model and stays the default, so existing users keep their
/// download and output. The 2.0 checkpoints add word timestamps (an alignment
/// head on the encoder) and a 256-slot decoder cache. Nano is the 450M model in
/// 8-bit; 2.0 is the full-size model, which FluidAudio ships in FP16 only
/// because INT8 weights destroy its output.
///
/// The FluidAudio `CohereAsrConfig.Model` bridge lives in the STT layer
/// (`CohereModelVariant+FluidAudio.swift`) so this preference type stays
/// Foundation-only. Raw values match FluidAudio's model ids.
public enum CohereModelVariant: String, CaseIterable, Codable, Sendable {
    case march2026 = "03-2026"
    case transcribe2Nano = "2.0-nano"
    case transcribe2 = "2.0"

    public var displayName: String {
        switch self {
        case .march2026: "Transcribe 03-2026"
        case .transcribe2Nano: "Transcribe 2.0 Nano"
        case .transcribe2: "Transcribe 2.0"
        }
    }

    /// Marketing-grade model identifier (Local Models row, `models list`).
    public var modelName: String {
        switch self {
        case .march2026: "Cohere Transcribe 03-2026"
        case .transcribe2Nano: "Cohere Transcribe 2.0 Nano"
        case .transcribe2: "Cohere Transcribe 2.0"
        }
    }

    public var coverageSummary: String {
        switch self {
        case .march2026:
            "Original 2B model. Plain text, no timestamps."
        case .transcribe2Nano:
            "Small 450M model. Includes word timestamps."
        case .transcribe2:
            "Full-size 2B model, highest accuracy. Includes word timestamps. Large download."
        }
    }

    /// Approximate on-disk download footprint, rounded so the copy doesn't
    /// read as falsely precise.
    public var approximateDownloadSize: String {
        switch self {
        case .march2026: "~2.1 GB"
        case .transcribe2Nano: "~600 MB"
        case .transcribe2: "~4.3 GB"
        }
    }

    /// The `macparakeet-cli models` id. 03-2026 keeps the original id so
    /// existing scripts continue to target it.
    public var cliModelID: String {
        switch self {
        case .march2026: "cohere-transcribe"
        case .transcribe2Nano: "cohere-transcribe-2-nano"
        case .transcribe2: "cohere-transcribe-2"
        }
    }

    /// Whether results carry word timings. The 2.0 checkpoints ship an
    /// alignment head; 03-2026 has none, so its transcripts stay plain text.
    public var providesWordTimestamps: Bool { self != .march2026 }
}

public struct SpeechEngineSelection: Codable, Equatable, Sendable {
    public let engine: SpeechEnginePreference
    public let language: String?

    public init(engine: SpeechEnginePreference, language: String? = nil) {
        self.engine = engine
        self.language = switch engine {
        case .parakeet:
            nil
        case .nemotron:
            SpeechEnginePreference.normalizeNemotronLanguage(language)
        case .whisper:
            SpeechEnginePreference.normalizeLanguage(language)
        case .cohere:
            // Cohere uses simple language subtags ("en", "fr", …); the engine
            // maps the primary subtag to a supported language (English default).
            SpeechEnginePreference.normalizeCohereLanguage(language)
        }
    }

    public static func current(defaults: UserDefaults = .standard) -> SpeechEngineSelection {
        let engine = SpeechEnginePreference.current(defaults: defaults)
        return selection(for: engine, defaults: defaults)
    }

    public static func liveSpeech(defaults: UserDefaults = .standard) -> SpeechEngineSelection {
        current(defaults: defaults)
    }

    /// Selection for file/media transcription and meetings. Missing persisted
    /// state inherits the dictation selection for a backward-compatible upgrade.
    public static func transcription(defaults: UserDefaults = .standard) -> SpeechEngineSelection {
        selection(for: SpeechEnginePreference.transcription(defaults: defaults), defaults: defaults)
    }

    public static func finalTranscription(
        defaults: UserDefaults = .standard
    ) -> SpeechEngineSelection {
        transcription(defaults: defaults)
    }

    private static func selection(
        for engine: SpeechEnginePreference,
        defaults: UserDefaults
    ) -> SpeechEngineSelection {
        let language: String? = switch engine {
        case .parakeet:
            nil
        case .nemotron:
            SpeechEnginePreference.nemotronDefaultLanguage(defaults: defaults)
        case .whisper:
            SpeechEnginePreference.whisperDefaultLanguage(defaults: defaults)
        case .cohere:
            SpeechEnginePreference.cohereDefaultLanguage(defaults: defaults)
        }
        return SpeechEngineSelection(engine: engine, language: language)
    }
}

/// Immutable routing captured when a meeting starts. Preview is best-effort
/// and may be unavailable; final is always the authoritative durable-audio
/// transcription route.
public struct MeetingSpeechPlan: Codable, Equatable, Sendable {
    public let preview: SpeechEngineSelection?
    public let final: SpeechEngineSelection

    public init(preview: SpeechEngineSelection?, final: SpeechEngineSelection) {
        self.preview = preview
        self.final = final
    }

    public static func resolve(
        live: SpeechEngineSelection,
        final: SpeechEngineSelection,
        liveCapabilities: SpeechEngineCapabilities?,
        liveTranscriptionEnabled: Bool = true
    ) -> MeetingSpeechPlan {
        let canPreview =
            liveTranscriptionEnabled
            && (liveCapabilities.map {
                $0.key.engine == live.engine && $0.supportsMeetingLivePreview
            } ?? false)
        return MeetingSpeechPlan(preview: canPreview ? live : nil, final: final)
    }
}

public struct SpeechEngineCapabilitySelection: Equatable, Sendable {
    public let selection: SpeechEngineSelection
    public let capabilities: SpeechEngineCapabilities

    public init(selection: SpeechEngineSelection, capabilities: SpeechEngineCapabilities) {
        precondition(
            selection.engine == capabilities.key.engine,
            "SpeechEngineCapabilitySelection engine mismatch: \(selection.engine.rawValue) != \(capabilities.key.engine.rawValue)"
        )
        self.selection = selection
        self.capabilities = capabilities
    }
}

public struct SpeechEngineLease: Equatable, Sendable {
    public let id: UUID
    public let selection: SpeechEngineSelection
    public let capabilities: SpeechEngineCapabilities?

    public init(
        id: UUID = UUID(),
        selection: SpeechEngineSelection,
        capabilities: SpeechEngineCapabilities? = nil
    ) {
        if let capabilities {
            precondition(
                selection.engine == capabilities.key.engine,
                "SpeechEngineLease engine mismatch: \(selection.engine.rawValue) != \(capabilities.key.engine.rawValue)"
            )
        }
        self.id = id
        self.selection = selection
        self.capabilities = capabilities
    }
}
