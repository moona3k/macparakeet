import FluidAudio

/// Bridges the Foundation-only ``CohereModelVariant`` preference to the
/// FluidAudio checkpoint and Hugging Face repo the runtime loads. Kept in the
/// STT layer so `SpeechEnginePreference.swift` never has to import FluidAudio.
extension CohereModelVariant {
    /// The FluidAudio checkpoint whose prompt, decoder layout and defaults
    /// `CoherePipeline` applies.
    var fluidAudioModel: CohereAsrConfig.Model {
        switch self {
        case .march2026: .transcribeMarch2026
        case .transcribe2Nano: .transcribe2Nano
        case .transcribe2: .transcribe2
        }
    }

    /// The repo (with its precision subfolder) the model downloads from:
    /// `q8` for 03-2026 and 2.0 Nano, `f16` for 2.0.
    var repo: Repo { fluidAudioModel.repo }

    /// Decoder build to load. 03-2026 stays on the 108-slot `.v2` decoder it
    /// has always used, so existing caches keep loading without a new
    /// download and its output does not change. The 2.0 repos ship only the
    /// 256-slot `.v4` decoder (the `x * x` re-export of FluidAudio #1242).
    var decoderVariant: CoherePipeline.DecoderVariant {
        switch self {
        case .march2026: .v2
        case .transcribe2Nano, .transcribe2: .v4
        }
    }

    /// The `ModelHub.download` variant that fetches ``requiredCacheFiles``.
    /// FluidAudio 0.18 changed the 03-2026 default set from the v2 decoder to
    /// the v3 decoder, so 03-2026 names `"v2"` explicitly to keep downloading
    /// the files it loads. The 2.0 default (`nil`) is the full word-timestamp
    /// set; `"base"` would skip it and fetch the pre-#1242 files (#1272).
    var downloadVariant: String? {
        switch self {
        case .march2026: "v2"
        case .transcribe2Nano, .transcribe2: nil
        }
    }

    /// The compiled files `CoherePipeline.loadModels` needs for this variant,
    /// relative to the variant's cache folder. For 2.0 this is the full
    /// word-timestamp set (the `x * x` v3 encoder, the v4 decoder, the
    /// alignment head and its tokenizer). Requiring all of it keeps a cache
    /// from an incomplete or "base" download (FluidAudio #1272: it fetches the
    /// pre-#1242 encoder and decoder, which decode garbage on some Neural
    /// Engines) from reading as ready.
    var requiredCacheFiles: [String] {
        switch self {
        case .march2026:
            [
                ModelNames.CohereTranscribe.encoderCompiledFile,
                ModelNames.CohereTranscribe.decoderCacheExternalV2CompiledFile,
                ModelNames.CohereTranscribe.vocab,
            ]
        case .transcribe2Nano, .transcribe2:
            ModelNames.CohereTranscribe.requiredModelsWithWordTimestamps.sorted()
        }
    }
}

extension CohereModelVariant {
    /// The telemetry `engine_variant` for this checkpoint under a compute
    /// policy. 03-2026 keeps reporting the bare policy (`ane`/`gpu`), as it did
    /// before the 2.0 checkpoints, so existing series stay comparable; 2.0
    /// checkpoints report both, e.g. `2.0-nano-ane`.
    public func telemetryVariantID(computePolicy: CohereTranscribeEngine.ComputePolicy) -> String {
        switch self {
        case .march2026: computePolicy.rawValue
        case .transcribe2Nano, .transcribe2: "\(rawValue)-\(computePolicy.rawValue)"
        }
    }

    /// The checkpoint a stored `engineVariant` came from. Transcripts store
    /// `telemetryVariantID`, so 2.0 rows read as their checkpoint and 03-2026
    /// rows (the bare compute policy) as 03-2026. Nil for rows without a
    /// value and for values from other engines.
    public static func fromEngineVariant(_ engineVariant: String?) -> CohereModelVariant? {
        guard let engineVariant else { return nil }
        return allCases.first { variant in
            CohereTranscribeEngine.ComputePolicy.allCases.contains {
                variant.telemetryVariantID(computePolicy: $0) == engineVariant
            }
        }
    }

    /// Every `telemetryVariantID` value, for the telemetry allowlist.
    static var allTelemetryVariantIDs: [String] {
        allCases.flatMap { variant in
            CohereTranscribeEngine.ComputePolicy.allCases.map {
                variant.telemetryVariantID(computePolicy: $0)
            }
        }
    }
}
