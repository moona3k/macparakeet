import Foundation

public enum SpeechEngineVariantKey: Hashable, Sendable, CustomStringConvertible {
    case parakeet(ParakeetModelVariant)
    case nemotron(NemotronModelVariant)
    case whisper(WhisperModelVariant)
    case cohere(CohereModelVariant)

    public static var allCases: [SpeechEngineVariantKey] {
        ParakeetModelVariant.allCases.map(SpeechEngineVariantKey.parakeet)
            + NemotronModelVariant.allCases.map(SpeechEngineVariantKey.nemotron)
            + WhisperModelVariant.allCases.map(SpeechEngineVariantKey.whisper)
            + CohereModelVariant.allCases.map(SpeechEngineVariantKey.cohere)
    }

    public var engine: SpeechEnginePreference {
        switch self {
        case .parakeet:
            .parakeet
        case .nemotron:
            .nemotron
        case .whisper:
            .whisper
        case .cohere:
            .cohere
        }
    }

    public var variantID: String? {
        switch self {
        case .parakeet(let variant):
            variant.rawValue
        case .nemotron(let variant):
            variant.rawValue
        case .whisper(let variant):
            variant.rawValue
        case .cohere(let variant):
            variant.rawValue
        }
    }

    public var description: String {
        if let variantID {
            "\(engine.rawValue):\(variantID)"
        } else {
            engine.rawValue
        }
    }
}

public struct SpeechEngineLanguagePolicy: Equatable, Sendable {
    public enum Mode: Equatable, Sendable {
        case automatic
        case fixed
        case selectable
    }

    public let mode: Mode
    public let defaultLanguage: String?
    public let supportedLanguageCodes: [String]?

    public static func automatic(
        defaultLanguage: String? = nil,
        supportedLanguageCodes: [String]? = nil
    ) -> SpeechEngineLanguagePolicy {
        SpeechEngineLanguagePolicy(
            mode: .automatic,
            defaultLanguage: defaultLanguage,
            supportedLanguageCodes: supportedLanguageCodes
        )
    }

    public static func fixed(_ language: String) -> SpeechEngineLanguagePolicy {
        SpeechEngineLanguagePolicy(
            mode: .fixed,
            defaultLanguage: language,
            supportedLanguageCodes: [language]
        )
    }

    public static func selectable(
        defaultLanguage: String? = nil,
        supportedLanguageCodes: [String]? = nil
    ) -> SpeechEngineLanguagePolicy {
        SpeechEngineLanguagePolicy(
            mode: .selectable,
            defaultLanguage: defaultLanguage,
            supportedLanguageCodes: supportedLanguageCodes
        )
    }
}

public enum SpeechEngineTelemetryVariant: Equatable, Sendable {
    case none
    case fixed(String)
    case cohereComputePolicy(CohereModelVariant)

    public func value(defaults: UserDefaults = .standard) -> String? {
        switch self {
        case .none:
            nil
        case .fixed(let value):
            value
        case .cohereComputePolicy(let variant):
            variant.telemetryVariantID(
                computePolicy: CohereTranscribeEngine.ComputePolicy.current(defaults: defaults)
            )
        }
    }
}

public struct SpeechEngineTelemetryIdentity: Equatable, Sendable {
    public let modelKind: TelemetryModelKind
    public let engineVariant: SpeechEngineTelemetryVariant
}

public struct SpeechEngineModelLifecycle: Equatable, Sendable {
    public let modelName: String
    public let variantID: String?
    public let selectableVariantIDs: [String]
    public let approximateDownloadSize: String?
    public let isUserDeletable: Bool
    public let minimumMemoryBytes: UInt64?
}

public struct SpeechEngineCapabilities: Equatable, Sendable {
    public let key: SpeechEngineVariantKey
    public let supportsNativeLiveDictation: Bool
    public let supportsTailPreview: Bool
    public let providesWordTimestamps: Bool
    public let supportedLanguages: SpeechEngineLanguagePolicy
    public let supportsCustomVocabulary: Bool
    public let modelLifecycle: SpeechEngineModelLifecycle
    public let telemetryIdentity: SpeechEngineTelemetryIdentity
    /// Whether meeting preview chunks may be routed to this engine. Preview
    /// segmentation requires word timings, so this defaults to
    /// ``providesWordTimestamps``. Cohere Transcribe 2.0 is the first engine
    /// where they diverge: it returns word timings but stays batch-only, so
    /// its rows opt out explicitly.
    public let supportsMeetingLivePreview: Bool

    public init(
        key: SpeechEngineVariantKey,
        supportsNativeLiveDictation: Bool,
        supportsTailPreview: Bool,
        providesWordTimestamps: Bool,
        supportedLanguages: SpeechEngineLanguagePolicy,
        supportsCustomVocabulary: Bool,
        modelLifecycle: SpeechEngineModelLifecycle,
        telemetryIdentity: SpeechEngineTelemetryIdentity,
        supportsMeetingLivePreview: Bool? = nil
    ) {
        self.key = key
        self.supportsNativeLiveDictation = supportsNativeLiveDictation
        self.supportsTailPreview = supportsTailPreview
        self.providesWordTimestamps = providesWordTimestamps
        self.supportedLanguages = supportedLanguages
        self.supportsCustomVocabulary = supportsCustomVocabulary
        self.modelLifecycle = modelLifecycle
        self.telemetryIdentity = telemetryIdentity
        self.supportsMeetingLivePreview = supportsMeetingLivePreview ?? providesWordTimestamps
    }
}

public struct SpeechEngineMemoryRequirementStatus: Equatable, Sendable {
    public let key: SpeechEngineVariantKey
    public let modelName: String
    public let minimumMemoryBytes: UInt64?
    public let physicalMemoryBytes: UInt64

    public var isSatisfied: Bool {
        guard let minimumMemoryBytes else { return true }
        return physicalMemoryBytes >= minimumMemoryBytes
    }

    public var minimumMemoryDescription: String? {
        guard let minimumMemoryBytes else { return nil }
        let gib: UInt64 = 1024 * 1024 * 1024
        let roundedUp = (minimumMemoryBytes + (gib - 1)) / gib
        return "\(roundedUp) GB"
    }

    public var insufficientMemoryMessage: String? {
        guard !isSatisfied, let minimumMemoryDescription else { return nil }
        return "\(modelName) needs \(minimumMemoryDescription) of memory or more — this Mac has less."
    }
}

public enum SpeechEngineCapabilityRegistry {
    /// Memory floor for the 2B Cohere checkpoints (03-2026 INT8, 2.0 FP16).
    public static let cohereMinimumMemoryBytes: UInt64 = 16 * 1024 * 1024 * 1024
    /// Memory floor for the 450M 2.0 Nano checkpoint (INT8 encoder of about
    /// 400 MB, FP16 decoder of about 75 MB).
    public static let cohereNanoMinimumMemoryBytes: UInt64 = 8 * 1024 * 1024 * 1024

    public static func cohereMinimumMemoryBytes(for variant: CohereModelVariant) -> UInt64 {
        switch variant {
        case .march2026, .transcribe2: cohereMinimumMemoryBytes
        case .transcribe2Nano: cohereNanoMinimumMemoryBytes
        }
    }

    public static let all: [SpeechEngineCapabilities] =
        makeParakeetRows() + makeNemotronRows() + makeWhisperRows() + makeCohereRows()

    private static let table = Dictionary(uniqueKeysWithValues: all.map { ($0.key, $0) })

    public static func capabilitiesIfPresent(for key: SpeechEngineVariantKey) -> SpeechEngineCapabilities? {
        table[key]
    }

    public static func capabilities(for key: SpeechEngineVariantKey) -> SpeechEngineCapabilities {
        guard let capabilities = capabilitiesIfPresent(for: key) else {
            preconditionFailure("Missing SpeechEngineCapabilities row for \(key)")
        }
        return capabilities
    }

    public static func memoryRequirementStatus(
        for key: SpeechEngineVariantKey,
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) -> SpeechEngineMemoryRequirementStatus {
        let capabilities = capabilities(for: key)
        return SpeechEngineMemoryRequirementStatus(
            key: key,
            modelName: capabilities.modelLifecycle.modelName,
            minimumMemoryBytes: capabilities.modelLifecycle.minimumMemoryBytes,
            physicalMemoryBytes: physicalMemoryBytes
        )
    }

    public static func satisfiesMemoryRequirement(
        for key: SpeechEngineVariantKey,
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) -> Bool {
        memoryRequirementStatus(for: key, physicalMemoryBytes: physicalMemoryBytes).isSatisfied
    }

    public static func variantKey(
        for engine: SpeechEnginePreference,
        parakeetModelVariant: ParakeetModelVariant = SpeechEnginePreference.defaultParakeetModelVariant,
        nemotronModelVariant: NemotronModelVariant = SpeechEnginePreference.defaultNemotronModelVariant,
        whisperModelVariant: String = SpeechEnginePreference.defaultWhisperModelVariant,
        cohereModelVariant: CohereModelVariant = SpeechEnginePreference.defaultCohereModelVariant
    ) -> SpeechEngineVariantKey? {
        switch engine {
        case .parakeet:
            .parakeet(parakeetModelVariant)
        case .nemotron:
            .nemotron(nemotronModelVariant)
        case .whisper:
            WhisperModelVariant.normalize(whisperModelVariant).map(SpeechEngineVariantKey.whisper)
        case .cohere:
            .cohere(cohereModelVariant)
        }
    }

    public static func capabilities(
        for engine: SpeechEnginePreference,
        parakeetModelVariant: ParakeetModelVariant = SpeechEnginePreference.defaultParakeetModelVariant,
        nemotronModelVariant: NemotronModelVariant = SpeechEnginePreference.defaultNemotronModelVariant,
        whisperModelVariant: String = SpeechEnginePreference.defaultWhisperModelVariant,
        cohereModelVariant: CohereModelVariant = SpeechEnginePreference.defaultCohereModelVariant
    ) -> SpeechEngineCapabilities? {
        guard let key = variantKey(
            for: engine,
            parakeetModelVariant: parakeetModelVariant,
            nemotronModelVariant: nemotronModelVariant,
            whisperModelVariant: whisperModelVariant,
            cohereModelVariant: cohereModelVariant
        ) else {
            return nil
        }
        return capabilities(for: key)
    }

    public static func memoryRequirementStatus(
        for engine: SpeechEnginePreference,
        parakeetModelVariant: ParakeetModelVariant = SpeechEnginePreference.defaultParakeetModelVariant,
        nemotronModelVariant: NemotronModelVariant = SpeechEnginePreference.defaultNemotronModelVariant,
        whisperModelVariant: String = SpeechEnginePreference.defaultWhisperModelVariant,
        cohereModelVariant: CohereModelVariant = SpeechEnginePreference.defaultCohereModelVariant,
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) -> SpeechEngineMemoryRequirementStatus? {
        guard let key = variantKey(
            for: engine,
            parakeetModelVariant: parakeetModelVariant,
            nemotronModelVariant: nemotronModelVariant,
            whisperModelVariant: whisperModelVariant,
            cohereModelVariant: cohereModelVariant
        ) else {
            return nil
        }
        return memoryRequirementStatus(for: key, physicalMemoryBytes: physicalMemoryBytes)
    }

    public static func satisfiesMemoryRequirement(
        for engine: SpeechEnginePreference,
        parakeetModelVariant: ParakeetModelVariant = SpeechEnginePreference.defaultParakeetModelVariant,
        nemotronModelVariant: NemotronModelVariant = SpeechEnginePreference.defaultNemotronModelVariant,
        whisperModelVariant: String = SpeechEnginePreference.defaultWhisperModelVariant,
        cohereModelVariant: CohereModelVariant = SpeechEnginePreference.defaultCohereModelVariant,
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) -> Bool {
        memoryRequirementStatus(
            for: engine,
            parakeetModelVariant: parakeetModelVariant,
            nemotronModelVariant: nemotronModelVariant,
            whisperModelVariant: whisperModelVariant,
            cohereModelVariant: cohereModelVariant,
            physicalMemoryBytes: physicalMemoryBytes
        )?.isSatisfied ?? true
    }

    private static func makeParakeetRows() -> [SpeechEngineCapabilities] {
        ParakeetModelVariant.allCases.map { variant in
            SpeechEngineCapabilities(
                key: .parakeet(variant),
                supportsNativeLiveDictation: variant.usesUnifiedEngine,
                supportsTailPreview: !variant.usesUnifiedEngine && variant != .orukeet,
                providesWordTimestamps: true,
                supportedLanguages: variant.isEnglishOnly ? .fixed("en") : .automatic(),
                supportsCustomVocabulary: !variant.usesUnifiedEngine && variant != .orukeet,
                modelLifecycle: SpeechEngineModelLifecycle(
                    modelName: variant.modelName,
                    variantID: variant.rawValue,
                    selectableVariantIDs: ParakeetModelVariant.allCases.map(\.rawValue),
                    approximateDownloadSize: variant.approximateDownloadSize,
                    isUserDeletable: true,
                    minimumMemoryBytes: nil
                ),
                telemetryIdentity: SpeechEngineTelemetryIdentity(
                    modelKind: .parakeetSTT,
                    engineVariant: .fixed(variant.rawValue)
                )
            )
        }
    }

    private static func makeNemotronRows() -> [SpeechEngineCapabilities] {
        NemotronModelVariant.allCases.map { variant in
            SpeechEngineCapabilities(
                key: .nemotron(variant),
                supportsNativeLiveDictation: true,
                supportsTailPreview: false,
                providesWordTimestamps: true,
                supportedLanguages: variant.isEnglishOnly ? .fixed("en") : .selectable(),
                supportsCustomVocabulary: false,
                modelLifecycle: SpeechEngineModelLifecycle(
                    modelName: variant.modelName,
                    variantID: variant.rawValue,
                    selectableVariantIDs: NemotronModelVariant.allCases.map(\.rawValue),
                    approximateDownloadSize: variant.approximateDownloadSize,
                    isUserDeletable: true,
                    minimumMemoryBytes: nil
                ),
                telemetryIdentity: SpeechEngineTelemetryIdentity(
                    modelKind: .nemotronSTT,
                    engineVariant: .fixed(variant.rawValue)
                )
            )
        }
    }

    private static func makeWhisperRows() -> [SpeechEngineCapabilities] {
        WhisperModelVariant.allCases.map { variant in
            SpeechEngineCapabilities(
                key: .whisper(variant),
                supportsNativeLiveDictation: false,
                supportsTailPreview: true,
                providesWordTimestamps: true,
                supportedLanguages: .selectable(
                    defaultLanguage: WhisperLanguageCatalog.autoCode,
                    supportedLanguageCodes: [WhisperLanguageCatalog.autoCode]
                        + WhisperLanguageCatalog.all.map(\.code)
                ),
                supportsCustomVocabulary: false,
                modelLifecycle: SpeechEngineModelLifecycle(
                    modelName: variant.modelName,
                    variantID: variant.rawValue,
                    selectableVariantIDs: WhisperModelVariant.allCases.map(\.rawValue),
                    approximateDownloadSize: variant.approximateDownloadSize,
                    isUserDeletable: true,
                    minimumMemoryBytes: nil
                ),
                telemetryIdentity: SpeechEngineTelemetryIdentity(
                    modelKind: .whisperSTT,
                    engineVariant: .fixed(variant.rawValue)
                )
            )
        }
    }

    private static func makeCohereRows() -> [SpeechEngineCapabilities] {
        CohereModelVariant.allCases.map { variant in
            SpeechEngineCapabilities(
                key: .cohere(variant),
                supportsNativeLiveDictation: false,
                supportsTailPreview: false,
                providesWordTimestamps: variant.providesWordTimestamps,
                supportedLanguages: .selectable(
                    defaultLanguage: "en",
                    supportedLanguageCodes: CohereTranscribeEngine.supportedLanguages.map(\.code)
                ),
                supportsCustomVocabulary: false,
                modelLifecycle: SpeechEngineModelLifecycle(
                    modelName: variant.modelName,
                    variantID: variant.rawValue,
                    selectableVariantIDs: CohereModelVariant.allCases.map(\.rawValue),
                    approximateDownloadSize: variant.approximateDownloadSize,
                    isUserDeletable: true,
                    minimumMemoryBytes: cohereMinimumMemoryBytes(for: variant)
                ),
                telemetryIdentity: SpeechEngineTelemetryIdentity(
                    modelKind: .cohereSTT,
                    engineVariant: .cohereComputePolicy(variant)
                ),
                // Batch-only on every checkpoint: 2.0's word timings feed
                // final transcripts, never meeting preview chunks.
                supportsMeetingLivePreview: false
            )
        }
    }
}
