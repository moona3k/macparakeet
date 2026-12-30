import ArgumentParser
import Foundation
import MacParakeetCore

struct CLIConfigKeySpec: Encodable, Equatable {
    let key: String
    let valueSyntax: String
    let allowedValues: [String]?
    let summary: String
}

/// `macparakeet-cli config` — read or write app preferences from the CLI.
///
/// Stores values in the same UserDefaults suite the GUI reads
/// (`com.macparakeet.MacParakeet`). This lets users who only install the CLI
/// (no GUI) persist preferences like opting out of telemetry — and a later GUI
/// install picks the same values up automatically. Without this, CLI-only
/// users would have no way to opt out of telemetry or set app-default
/// transcription state for agent-driven smoke tests.
struct ConfigCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "config",
        abstract: "Read or write CLI/app configuration values.",
        discussion: """
        Configuration is stored in the shared MacParakeet UserDefaults suite \
        (com.macparakeet.MacParakeet). The GUI and CLI read the same suite, so \
        values set here apply to later app-default reads. A running GUI may \
        cache some settings until relaunch or an in-app change.

        Supported keys:
          telemetry                 on|off                         default: on
          processing-mode           raw|clean                       default: raw
          spoken-punctuation        on|off                          default: on
                                    (Clean dictation only; transcripts never convert)
          remove-um-filler          on|off                          default: on
                                    (Clean processing; off keeps
                                    Portuguese/German um)
          speech-engine             parakeet|nemotron|whisper|cohere default: parakeet
          parakeet-model            v3|v2|unified|orukeet                   default: v3
                                    (v3=supported languages, v2=English
                                    timestamps, unified=readable English timestamps,
                                    orukeet=multilingual preview)
          nemotron-model            multilingual-1120ms|            default: multilingual-1120ms
                                    english-1120ms (Beta streaming)
          nemotron-language         auto|<Nemotron language code>   default: auto
                                    (multilingual build only)
          whisper-language          auto|<Whisper language code>    default: auto
          cohere-language           <Cohere language code>          default: en (no auto)
          cohere-model              03-2026|2.0-nano|2.0            default: 03-2026
                                    (2.0-nano under 16 GB of memory;
                                    2.0-nano and 2.0 add word timestamps)
          speaker-detection         on|off                          default: on
          meeting-speaker-detection on|off                          default: on
          custom-vocabulary-boosting on|off                         default: off
          auto-meeting-titles       on|off                          default: on
          meeting-ai-output-language follow-transcript|            default: follow-transcript
                                    <Whisper language code>
                                    (language of AI results, not speech)
          voice-return-enabled      on|off                          default: off
          voice-return-triggers     phrase[|phrase...]              default: press return
          play-dictation-capture-sounds
                                    on|off                          default: off
          escape-cancels-dictation  on|off                          default: on
          preserve-discarded-dictations on|off                      default: off
          save-transcription-audio  on|off                          default: on
          meeting-audio-retention   keep-forever|                   default: keep-forever
                                    delete-after-<1-365>-days|
                                    <1-365>d|
                                    delete-immediately
          meeting-audio-source      microphone-and-system|          default: microphone-and-system
                                    microphone-only|
                                    system-only
          start-meetings-muted      on|off                          default: off
          save-meeting-audio        on|off                          legacy alias
          youtube-audio-quality     m4a|best-available              default: m4a
          meeting-artifacts-folder  absolute path|default           default: app support
          meeting-hook-enabled      on|off                          default: off
          meeting-hook-path         absolute executable path|none    default: none
          meeting-hook-timeout      seconds (1-300)                 default: 20

        Full event catalog:
          https://github.com/moona3k/macparakeet/blob/main/docs/telemetry.md

        Per-process overrides (env vars, do not require `config set`):
          MACPARAKEET_TELEMETRY=0   Force-off for one invocation
          MACPARAKEET_TELEMETRY=1   Force-on for one invocation
          DO_NOT_TRACK=1            Force-off (industry-standard signal)
          CI=true                   Auto-disabled in CI environments
        """,
        subcommands: [GetCommand.self, SetCommand.self, ListCommand.self]
    )

    /// Keys recognized by `get`/`set`/`list`.
    static let supportedKeySpecs: [CLIConfigKeySpec] = [
        CLIConfigKeySpec(
            key: "telemetry",
            valueSyntax: "on|off",
            allowedValues: ["on", "off"],
            summary: "Enable or disable telemetry."
        ),
        CLIConfigKeySpec(
            key: "processing-mode",
            valueSyntax: "raw|clean",
            allowedValues: ["raw", "clean"],
            summary: "Default dictation text processing mode."
        ),
        CLIConfigKeySpec(
            key: "spoken-punctuation",
            valueSyntax: "on|off",
            allowedValues: ["on", "off"],
            summary: "Convert spoken question/exclamation marks in Clean dictation. File, URL, and meeting transcripts never convert."
        ),
        CLIConfigKeySpec(
            key: "remove-um-filler",
            valueSyntax: "on|off",
            allowedValues: ["on", "off"],
            summary: "Clean processing strips standalone English hesitation um. Turn off to keep Portuguese/German um."
        ),
        CLIConfigKeySpec(
            key: "speech-engine",
            valueSyntax: "parakeet|nemotron|whisper|cohere",
            allowedValues: ["parakeet", "nemotron", "whisper", "cohere"],
            summary: "Default speech recognition engine for app-default transcription."
        ),
        CLIConfigKeySpec(
            key: "parakeet-model",
            valueSyntax: "v3|v2|unified|orukeet",
            allowedValues: ["v3", "v2", "unified", "orukeet"],
            summary: "Default Parakeet build: v3 supported languages, v2 English timestamps, Unified readable English timestamps, or orukeet (multilingual preview)."
        ),
        CLIConfigKeySpec(
            key: "nemotron-model",
            valueSyntax: "multilingual-1120ms|english-1120ms",
            allowedValues: ["multilingual-1120ms", "english-1120ms"],
            summary: "Default Nemotron Beta streaming build."
        ),
        CLIConfigKeySpec(
            key: "nemotron-language",
            valueSyntax: "auto|<Nemotron language code>",
            allowedValues: nil,
            summary: "Default Nemotron language hint for the multilingual build; auto uses engine detection when available."
        ),
        CLIConfigKeySpec(
            key: "whisper-language",
            valueSyntax: "auto|<Whisper language code>",
            allowedValues: nil,
            summary: "Default Whisper language hint; auto detects when possible."
        ),
        CLIConfigKeySpec(
            key: "cohere-language",
            valueSyntax: CohereTranscribeEngine.supportedLanguages.map(\.code).joined(separator: "|"),
            allowedValues: CohereTranscribeEngine.supportedLanguages.map(\.code),
            summary: "Default Cohere Transcribe language; Cohere has no auto-detect."
        ),
        CLIConfigKeySpec(
            key: "cohere-model",
            valueSyntax: CohereModelVariant.allCases.map(\.rawValue).joined(separator: "|"),
            allowedValues: CohereModelVariant.allCases.map(\.rawValue),
            summary: "Default Cohere Transcribe model: 03-2026 plain text, or 2.0-nano and 2.0 with word timestamps."
        ),
        CLIConfigKeySpec(
            key: "speaker-detection",
            valueSyntax: "on|off",
            allowedValues: ["on", "off"],
            summary: "Default file and URL transcription speaker detection."
        ),
        CLIConfigKeySpec(
            key: "meeting-speaker-detection",
            valueSyntax: "on|off",
            allowedValues: ["on", "off"],
            summary: "Default meeting recording speaker detection."
        ),
        CLIConfigKeySpec(
            key: "custom-vocabulary-boosting",
            valueSyntax: "on|off",
            allowedValues: ["on", "off"],
            summary: "Enable Parakeet TDT recognition-time boosting for enabled custom words without replacement text. Default off; Settings shows status but has no toggle."
        ),
        CLIConfigKeySpec(
            key: "auto-meeting-titles",
            valueSyntax: "on|off",
            allowedValues: ["on", "off"],
            summary: "Enable or disable automatic meeting title generation."
        ),
        CLIConfigKeySpec(
            key: "meeting-ai-output-language",
            valueSyntax: "follow-transcript|<Whisper language code>",
            allowedValues: nil,
            summary: "Language for generated AI results; accepts follow-transcript, a Whisper language code, or an English language name."
        ),
        CLIConfigKeySpec(
            key: "voice-return-enabled",
            valueSyntax: "on|off",
            allowedValues: ["on", "off"],
            summary: "Enable or disable Voice Return phrase insertion."
        ),
        CLIConfigKeySpec(
            key: "voice-return-triggers",
            valueSyntax: "phrase[|phrase...]",
            allowedValues: nil,
            summary: "Voice Return trigger phrases separated by |."
        ),
        CLIConfigKeySpec(
            key: "play-dictation-capture-sounds",
            valueSyntax: "on|off",
            allowedValues: ["on", "off"],
            summary: "Play short cues when dictation capture starts and stops."
        ),
        CLIConfigKeySpec(
            key: "escape-cancels-dictation",
            valueSyntax: "on|off",
            allowedValues: ["on", "off"],
            summary: "Whether Escape cancels a live dictation."
        ),
        CLIConfigKeySpec(
            key: "preserve-discarded-dictations",
            valueSyntax: "on|off",
            allowedValues: ["on", "off"],
            summary: "Save cancelled dictations to History instead of deleting them."
        ),
        CLIConfigKeySpec(
            key: "save-transcription-audio",
            valueSyntax: "on|off",
            allowedValues: ["on", "off"],
            summary: "Persist source audio for file/media transcriptions."
        ),
        CLIConfigKeySpec(
            key: "meeting-audio-retention",
            valueSyntax: "keep-forever|delete-immediately|delete-after-<1-365>-days|<1-365>d",
            allowedValues: nil,
            summary: "Meeting audio retention policy."
        ),
        CLIConfigKeySpec(
            key: "meeting-audio-source",
            valueSyntax: "microphone-and-system|microphone-only|system-only",
            allowedValues: ["microphone-and-system", "microphone-only", "system-only"],
            summary: "Default meeting capture source mode."
        ),
        CLIConfigKeySpec(
            key: "start-meetings-muted",
            valueSyntax: "on|off",
            allowedValues: ["on", "off"],
            summary: "Start microphone-capturing meetings muted until this setting is turned off."
        ),
        CLIConfigKeySpec(
            key: "save-meeting-audio",
            valueSyntax: "on|off",
            allowedValues: ["on", "off"],
            summary: "Legacy alias for meeting audio retention."
        ),
        CLIConfigKeySpec(
            key: "youtube-audio-quality",
            valueSyntax: "m4a|best-available",
            allowedValues: ["m4a", "best-available"],
            summary: "Downloaded media audio quality."
        ),
        CLIConfigKeySpec(
            key: "meeting-artifacts-folder",
            valueSyntax: "absolute path|default",
            allowedValues: ["default"],
            summary: "Meeting artifact folder override."
        ),
        CLIConfigKeySpec(
            key: "meeting-hook-enabled",
            valueSyntax: "on|off",
            allowedValues: ["on", "off"],
            summary: "Enable or disable the meeting automation hook."
        ),
        CLIConfigKeySpec(
            key: "meeting-hook-path",
            valueSyntax: "absolute executable path|none",
            allowedValues: ["none"],
            summary: "Executable invoked by the meeting automation hook."
        ),
        CLIConfigKeySpec(
            key: "meeting-hook-timeout",
            valueSyntax: "seconds 1-300",
            allowedValues: nil,
            summary: "Meeting automation hook timeout in seconds."
        ),
    ]
    static let supportedKeys: [String] = supportedKeySpecs.map(\.key)

    // MARK: - Subcommands

    struct GetCommand: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "get",
            abstract: "Print the current value of a configuration key."
        )

        @Argument(help: "Configuration key. Supported: \(ConfigCommand.supportedKeys.joined(separator: ", ")).")
        var key: String

        @Flag(name: .long, help: "Emit JSON instead of plain text.")
        var json: Bool = false

        func run() throws {
            try emitJSONOrRethrow(json: json) {
                let canonicalKey = try ConfigCommand.canonicalKey(key)
                let value = try ConfigCommand.read(key: canonicalKey)
                try printResult(key: canonicalKey, value: value, json: json)
            }
        }
    }

    struct SetCommand: ParsableCommand, CLITelemetryMetadataProviding {
        static let configuration = CommandConfiguration(
            commandName: "set",
            abstract: "Write a configuration value."
        )

        @Argument(help: "Configuration key. Supported: \(ConfigCommand.supportedKeys.joined(separator: ", ")).")
        var key: String

        @Argument(help: "Value (e.g. on/off, true/false, 1/0).")
        var value: String

        @Flag(name: .long, help: "Emit JSON instead of plain text.")
        var json: Bool = false

        var cliTelemetryMetadata: CLITelemetry.OperationMetadata {
            CLITelemetry.OperationMetadata(
                command: ConfigCommand.configuration.commandName ?? "config",
                subcommand: Self.configuration.commandName ?? "set",
                json: json,
                suppressEvent: Self.suppressesTelemetryEvent(key: key, value: value)
            )
        }

        func run() throws {
            try emitJSONOrRethrow(json: json) {
                let canonicalKey = try ConfigCommand.canonicalKey(key)
                let written = try ConfigCommand.write(key: canonicalKey, value: value)
                try printResult(key: canonicalKey, value: written, json: json)
            }
        }

        static func suppressesTelemetryEvent(key: String, value: String) -> Bool {
            (try? ConfigCommand.canonicalKey(key)) == "telemetry"
                && (try? ConfigCommand.parseBool(value, key: key)) == false
        }
    }

    struct ListCommand: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "list",
            abstract: "Print all configurable keys and their current values."
        )

        @Flag(name: .long, help: "Emit JSON instead of plain text.")
        var json: Bool = false

        func run() throws {
            try emitJSONOrRethrow(json: json) {
                var entries: [(String, String)] = []
                for key in ConfigCommand.supportedKeys {
                    entries.append((key, try ConfigCommand.read(key: key)))
                }
                if json {
                    let dict = Dictionary(uniqueKeysWithValues: entries)
                    try printJSON(dict)
                } else {
                    for (key, value) in entries {
                        print("\(key) = \(value)")
                    }
                }
            }
        }
    }

    // MARK: - Read / Write
    //
    // Both throw `ValidationError` for unsupported keys / invalid values so the
    // CLI's `--json` failure envelope contract picks them up with
    // `errorType: "validation"` and exit code 2 (misuse). See
    // `Sources/CLI/CHANGELOG.md` "Exit codes" / "--json failure envelope".

    static func read(key: String, defaults: UserDefaults? = nil) throws -> String {
        let store = defaults ?? macParakeetAppDefaults()
        switch try canonicalKey(key) {
        case "telemetry":
            let on = AppPreferences.isTelemetryEnabled(defaults: store)
            return on ? "on" : "off"
        case "processing-mode":
            let raw = store.string(forKey: UserDefaultsAppRuntimePreferences.processingModeKey)
            return (Dictation.ProcessingMode(rawValue: raw ?? Dictation.ProcessingMode.raw.rawValue) ?? .raw).rawValue
        case "spoken-punctuation":
            let on = UserDefaultsAppRuntimePreferences.spokenPunctuationEnabled(defaults: store)
            return on ? "on" : "off"
        case "remove-um-filler":
            let on = UserDefaultsAppRuntimePreferences.removeUmFiller(defaults: store)
            return on ? "on" : "off"
        case "speech-engine":
            return SpeechEnginePreference.current(defaults: store).rawValue
        case "parakeet-model":
            return SpeechEnginePreference.parakeetModelVariant(defaults: store).rawValue
        case "nemotron-model":
            return SpeechEnginePreference.nemotronModelVariant(defaults: store).rawValue
        case "nemotron-language":
            return SpeechEnginePreference.nemotronDefaultLanguage(defaults: store) ?? "auto"
        case "whisper-language":
            return SpeechEnginePreference.whisperDefaultLanguage(defaults: store) ?? WhisperLanguageCatalog.autoCode
        case "cohere-language":
            return SpeechEnginePreference.cohereDefaultLanguage(defaults: store) ?? "en"
        case "cohere-model":
            return SpeechEnginePreference.cohereModelVariant(defaults: store).rawValue
        case "speaker-detection":
            let on = UserDefaultsAppRuntimePreferences.speakerDiarizationEnabled(defaults: store)
            return on ? "on" : "off"
        case "meeting-speaker-detection":
            let on = UserDefaultsAppRuntimePreferences.meetingSpeakerDiarizationEnabled(defaults: store)
            return on ? "on" : "off"
        case "custom-vocabulary-boosting":
            return UserDefaultsAppRuntimePreferences(defaults: store)
                .customVocabularyRecognitionBoostingEnabled ? "on" : "off"
        case "auto-meeting-titles":
            let on = store.object(forKey: UserDefaultsAppRuntimePreferences.autoGenerateMeetingTitlesKey) as? Bool ?? true
            return on ? "on" : "off"
        case "meeting-ai-output-language":
            return MeetingAIOutputLanguagePolicy.current(defaults: store).configurationValue
        case "voice-return-enabled":
            let on = store.object(forKey: UserDefaultsAppRuntimePreferences.voiceReturnEnabledKey) as? Bool ?? false
            return on ? "on" : "off"
        case "voice-return-triggers":
            return displayVoiceReturnTriggers(
                UserDefaultsAppRuntimePreferences.voiceReturnTriggerList(defaults: store)
            )
        case "play-dictation-capture-sounds":
            return UserDefaultsAppRuntimePreferences.playDictationCaptureSounds(defaults: store) ? "on" : "off"
        case "escape-cancels-dictation":
            return UserDefaultsAppRuntimePreferences.escapeCancelsDictation(defaults: store) ? "on" : "off"
        case "preserve-discarded-dictations":
            return UserDefaultsAppRuntimePreferences.preserveDiscardedDictations(defaults: store) ? "on" : "off"
        case "save-transcription-audio":
            let on = store.object(forKey: UserDefaultsAppRuntimePreferences.saveTranscriptionAudioKey) as? Bool ?? true
            return on ? "on" : "off"
        case "meeting-audio-retention":
            return UserDefaultsAppRuntimePreferences.meetingAudioRetention(defaults: store).configurationValue
        case "meeting-audio-source":
            return MeetingAudioSourceMode.current(defaults: store).configurationValue
        case "start-meetings-muted":
            return UserDefaultsAppRuntimePreferences.startMeetingsMuted(defaults: store) ? "on" : "off"
        case "save-meeting-audio":
            let on = UserDefaultsAppRuntimePreferences(defaults: store).shouldSaveMeetingAudio
            return on ? "on" : "off"
        case "youtube-audio-quality":
            return displayYouTubeAudioQuality(YouTubeAudioQuality.current(defaults: store))
        case "meeting-artifacts-folder":
            return AppPaths.configuredMeetingRecordingsDir(defaults: store)
        case "meeting-hook-enabled":
            let on = store.object(forKey: MeetingAutomationHookConfiguration.enabledKey) as? Bool ?? false
            return on ? "on" : "off"
        case "meeting-hook-path":
            return store.string(forKey: MeetingAutomationHookConfiguration.executablePathKey)
                .flatMap { MeetingAutomationHookConfiguration.normalizedExecutablePath($0) }
                ?? "none"
        case "meeting-hook-timeout":
            let timeout = store.object(forKey: MeetingAutomationHookConfiguration.timeoutSecondsKey) as? Double
                ?? MeetingAutomationHookConfiguration.defaultTimeoutSeconds
            return displayTimeout(MeetingAutomationHookConfiguration.clampedTimeout(timeout))
        default:
            throw unknownKeyError(key)
        }
    }

    /// Writes the value and returns the canonical normalized form actually persisted
    /// (e.g. "on"/"off" for booleans).
    @discardableResult
    static func write(
        key: String,
        value: String,
        defaults: UserDefaults? = nil,
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) throws -> String {
        let store = defaults ?? macParakeetAppDefaults()
        switch try canonicalKey(key) {
        case "telemetry":
            let parsed = try parseBool(value, key: key)
            store.set(parsed, forKey: AppPreferences.telemetryEnabledKey)
            return parsed ? "on" : "off"
        case "processing-mode":
            let mode = try parseProcessingMode(value)
            store.set(mode.rawValue, forKey: UserDefaultsAppRuntimePreferences.processingModeKey)
            return mode.rawValue
        case "spoken-punctuation":
            let parsed = try parseBool(value, key: key)
            store.set(parsed, forKey: UserDefaultsAppRuntimePreferences.spokenPunctuationEnabledKey)
            return parsed ? "on" : "off"
        case "remove-um-filler":
            let parsed = try parseBool(value, key: key)
            store.set(parsed, forKey: UserDefaultsAppRuntimePreferences.removeUmFillerKey)
            return parsed ? "on" : "off"
        case "speech-engine":
            let engine = try parseSpeechEngine(value)
            try validateCLISpeechEngineMemoryRequirement(
                for: engine,
                physicalMemoryBytes: physicalMemoryBytes
            )
            engine.save(to: store)
            return engine.rawValue
        case "parakeet-model":
            let variant = try parseParakeetModelVariant(value)
            SpeechEnginePreference.saveParakeetModelVariant(variant, defaults: store)
            return variant.rawValue
        case "nemotron-model":
            let variant = try parseNemotronModelVariant(value)
            SpeechEnginePreference.saveNemotronModelVariant(variant, defaults: store)
            return variant.rawValue
        case "nemotron-language":
            let language = try parseNemotronLanguage(value)
            SpeechEnginePreference.saveNemotronDefaultLanguage(language, defaults: store)
            // The value persists either way (it applies the moment the
            // multilingual build is selected again); the note goes to stderr so
            // stdout/--json output stays contract-stable.
            if SpeechEnginePreference.nemotronModelVariant(defaults: store).isEnglishOnly {
                printErr("Note: nemotron-model is english-1120ms; nemotron-language applies only to the multilingual build.")
            }
            return language ?? "auto"
        case "whisper-language":
            let language = try parseWhisperLanguage(value)
            SpeechEnginePreference.saveWhisperDefaultLanguage(language, defaults: store)
            return language ?? WhisperLanguageCatalog.autoCode
        case "cohere-language":
            let language = try parseCohereLanguage(value)
            SpeechEnginePreference.saveCohereDefaultLanguage(language, defaults: store)
            return language
        case "cohere-model":
            let variant = try parseCohereModelVariant(value)
            SpeechEnginePreference.saveCohereModelVariant(variant, defaults: store)
            return variant.rawValue
        case "speaker-detection":
            let parsed = try parseBool(value, key: key)
            store.set(parsed, forKey: UserDefaultsAppRuntimePreferences.speakerDiarizationKey)
            return parsed ? "on" : "off"
        case "meeting-speaker-detection":
            let parsed = try parseBool(value, key: key)
            store.set(parsed, forKey: UserDefaultsAppRuntimePreferences.meetingSpeakerDiarizationKey)
            return parsed ? "on" : "off"
        case "custom-vocabulary-boosting":
            let parsed = try parseBool(value, key: key)
            store.set(
                parsed,
                forKey: UserDefaultsAppRuntimePreferences.customVocabularyRecognitionBoostingEnabledKey
            )
            return parsed ? "on" : "off"
        case "auto-meeting-titles":
            let parsed = try parseBool(value, key: key)
            store.set(parsed, forKey: UserDefaultsAppRuntimePreferences.autoGenerateMeetingTitlesKey)
            return parsed ? "on" : "off"
        case "meeting-ai-output-language":
            let policy = try parseMeetingAIOutputLanguage(value)
            MeetingAIOutputLanguagePolicy.save(policy, defaults: store)
            return policy.configurationValue
        case "voice-return-enabled":
            let parsed = try parseBool(value, key: key)
            store.set(parsed, forKey: UserDefaultsAppRuntimePreferences.voiceReturnEnabledKey)
            return parsed ? "on" : "off"
        case "voice-return-triggers":
            let triggers = try parseVoiceReturnTriggers(value)
            store.set(triggers, forKey: UserDefaultsAppRuntimePreferences.voiceReturnTriggersKey)
            store.set(triggers.first, forKey: UserDefaultsAppRuntimePreferences.voiceReturnTriggerKey)
            return displayVoiceReturnTriggers(triggers)
        case "play-dictation-capture-sounds":
            let parsed = try parseBool(value, key: key)
            store.set(parsed, forKey: UserDefaultsAppRuntimePreferences.playDictationCaptureSoundsKey)
            return parsed ? "on" : "off"
        case "escape-cancels-dictation":
            let parsed = try parseBool(value, key: key)
            store.set(parsed, forKey: UserDefaultsAppRuntimePreferences.escapeCancelsDictationKey)
            return parsed ? "on" : "off"
        case "preserve-discarded-dictations":
            let parsed = try parseBool(value, key: key)
            store.set(parsed, forKey: UserDefaultsAppRuntimePreferences.preserveDiscardedDictationsKey)
            return parsed ? "on" : "off"
        case "save-transcription-audio":
            let parsed = try parseBool(value, key: key)
            store.set(parsed, forKey: UserDefaultsAppRuntimePreferences.saveTranscriptionAudioKey)
            return parsed ? "on" : "off"
        case "meeting-audio-retention":
            let retention = try parseMeetingAudioRetention(value)
            UserDefaultsAppRuntimePreferences.saveMeetingAudioRetention(retention, defaults: store)
            return retention.configurationValue
        case "meeting-audio-source":
            let mode = try parseMeetingAudioSourceMode(value)
            store.set(mode.rawValue, forKey: UserDefaultsAppRuntimePreferences.meetingAudioSourceModeKey)
            return mode.configurationValue
        case "start-meetings-muted":
            let parsed = try parseBool(value, key: key)
            store.set(parsed, forKey: UserDefaultsAppRuntimePreferences.startMeetingsMutedKey)
            return parsed ? "on" : "off"
        case "save-meeting-audio":
            let parsed = try parseBool(value, key: key)
            UserDefaultsAppRuntimePreferences.saveMeetingAudioRetention(
                parsed ? .keepForever : .deleteImmediately,
                defaults: store
            )
            return parsed ? "on" : "off"
        case "youtube-audio-quality":
            let quality = try parseYouTubeAudioQuality(value)
            store.set(quality.rawValue, forKey: UserDefaultsAppRuntimePreferences.youtubeAudioQualityKey)
            return displayYouTubeAudioQuality(quality)
        case "meeting-artifacts-folder":
            let folder = try parseMeetingArtifactsFolder(value)
            if let folder {
                try FileManager.default.createDirectory(
                    at: URL(fileURLWithPath: folder, isDirectory: true),
                    withIntermediateDirectories: true
                )
                store.set(folder, forKey: AppPaths.meetingArtifactsFolderKey)
                return folder
            }
            store.removeObject(forKey: AppPaths.meetingArtifactsFolderKey)
            return AppPaths.defaultMeetingRecordingsDir
        case "meeting-hook-enabled":
            let parsed = try parseBool(value, key: key)
            store.set(parsed, forKey: MeetingAutomationHookConfiguration.enabledKey)
            return parsed ? "on" : "off"
        case "meeting-hook-path":
            let path = try parseMeetingHookPath(value)
            if let path {
                guard FileManager.default.isExecutableFile(atPath: path) else {
                    throw ValidationError("Invalid value for meeting-hook-path: '\(value)'. The path must exist and be executable.")
                }
                store.set(path, forKey: MeetingAutomationHookConfiguration.executablePathKey)
                return path
            }
            store.removeObject(forKey: MeetingAutomationHookConfiguration.executablePathKey)
            return "none"
        case "meeting-hook-timeout":
            let timeout = try parseMeetingHookTimeout(value)
            store.set(timeout, forKey: MeetingAutomationHookConfiguration.timeoutSecondsKey)
            return displayTimeout(timeout)
        default:
            throw unknownKeyError(key)
        }
    }

    static func canonicalKey(_ key: String) throws -> String {
        let normalized = key.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
        if supportedKeys.contains(normalized) {
            return normalized
        }
        throw unknownKeyError(key)
    }

    static func parseBool(_ value: String, key: String) throws -> Bool {
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch v {
        case "on", "true", "yes", "1", "enable", "enabled":
            return true
        case "off", "false", "no", "0", "disable", "disabled":
            return false
        default:
            throw ValidationError("Invalid value for \(key): '\(value)'. Use on/off (or true/false, yes/no, 1/0).")
        }
    }

    static func parseProcessingMode(_ value: String) throws -> Dictation.ProcessingMode {
        let raw = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let mode = Dictation.ProcessingMode(rawValue: raw) else {
            throw ValidationError("Invalid value for processing-mode: '\(value)'. Use raw or clean.")
        }
        return mode
    }

    static func parseSpeechEngine(_ value: String) throws -> SpeechEnginePreference {
        let raw = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let engine = SpeechEnginePreference(rawValue: raw) else {
            throw ValidationError("Invalid value for speech-engine: '\(value)'. Use parakeet, nemotron, whisper, or cohere.")
        }
        return engine
    }

    /// Accepts the canonical `v3`/`v2`/`unified` ids plus the friendlier
    /// `multilingual`/`english` aliases so users can express intent either way.
    static func parseParakeetModelVariant(_ value: String) throws -> ParakeetModelVariant {
        let raw = value.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
        switch raw {
        case "v3", "multilingual", "multi":
            return .v3
        case "v2", "english", "english-only", "en":
            return .v2
        case "unified", "english-unified", "unified-offline":
            return .unified
        case "orukeet":
            return .orukeet
        default:
            throw ValidationError("Invalid value for parakeet-model: '\(value)'. Use v3 (multilingual), v2 (English-only), unified (English-only with punctuation/capitalization), or orukeet (multilingual preview).")
        }
    }

    /// Accepts the canonical tier ids plus the friendlier
    /// `multilingual`/`english` aliases, mirroring `parseParakeetModelVariant`.
    static func parseNemotronModelVariant(_ value: String) throws -> NemotronModelVariant {
        let raw = value.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
        switch raw {
        case "multilingual-1120ms", "multilingual", "multi":
            return .multilingual1120
        case "english-1120ms", "english", "english-only", "en":
            return .english1120
        default:
            throw ValidationError("Invalid value for nemotron-model: '\(value)'. Use multilingual-1120ms or english-1120ms.")
        }
    }

    /// Accepts the stored model ids (`03-2026`, `2.0-nano`, `2.0`) and the
    /// `models list` ids (`cohere-transcribe`, `cohere-transcribe-2-nano`,
    /// `cohere-transcribe-2`).
    static func parseCohereModelVariant(_ value: String) throws -> CohereModelVariant {
        let raw = value.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
        if let variant = CohereModelVariant(rawValue: raw)
            ?? CohereModelVariant.allCases.first(where: { $0.cliModelID == raw })
        {
            return variant
        }
        let allowed = CohereModelVariant.allCases.map(\.rawValue).joined(separator: ", ")
        throw ValidationError("Invalid value for cohere-model: '\(value)'. Use one of: \(allowed).")
    }

    static func parseWhisperLanguage(_ value: String) throws -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = trimmed.lowercased()
        if lowered == WhisperLanguageCatalog.autoCode || lowered == "auto-detect" {
            return nil
        }
        guard let language = SpeechEnginePreference.normalizeLanguage(trimmed) else {
            throw ValidationError("Invalid value for whisper-language: '\(value)'. Use auto or a Whisper language code.")
        }
        return language
    }

    static func parseNemotronLanguage(_ value: String) throws -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = trimmed.lowercased()
        if lowered == "auto" || lowered == "auto-detect" {
            return nil
        }
        guard let language = SpeechEnginePreference.normalizeNemotronLanguage(trimmed) else {
            throw ValidationError("Invalid value for nemotron-language: '\(value)'. Use auto or a language code such as en-US, ko, or zh-CN.")
        }
        return language
    }

    static func parseCohereLanguage(_ value: String) throws -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let language = SpeechEnginePreference.normalizeCohereLanguage(trimmed) else {
            let supported = CohereTranscribeEngine.supportedLanguages.map(\.code).joined(separator: ", ")
            throw ValidationError("Invalid value for cohere-language: '\(value)'. Use one of: \(supported).")
        }
        return language
    }

    static func parseYouTubeAudioQuality(_ value: String) throws -> YouTubeAudioQuality {
        let raw = value.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
        switch raw {
        case "m4a":
            return .m4a
        case "best-available", "bestavailable":
            return .bestAvailable
        default:
            throw ValidationError("Invalid value for youtube-audio-quality: '\(value)'. Use m4a or best-available.")
        }
    }

    static func displayYouTubeAudioQuality(_ quality: YouTubeAudioQuality) -> String {
        switch quality {
        case .m4a:
            return "m4a"
        case .bestAvailable:
            return "best-available"
        }
    }

    static func parseMeetingAudioRetention(_ value: String) throws -> MeetingAudioRetention {
        guard let retention = MeetingAudioRetention.parseConfigurationValue(value) else {
            throw ValidationError("Invalid value for meeting-audio-retention: '\(value)'. Use keep-forever, delete-immediately, delete-after-<1-365>-days, or <1-365>d.")
        }
        return retention
    }

    static func parseMeetingAudioSourceMode(_ value: String) throws -> MeetingAudioSourceMode {
        guard let mode = MeetingAudioSourceMode.parseConfigurationValue(value) else {
            throw ValidationError("Invalid value for meeting-audio-source: '\(value)'. Use microphone-and-system, microphone-only, or system-only.")
        }
        return mode
    }

    static func parseMeetingAIOutputLanguage(_ value: String) throws -> MeetingAIOutputLanguagePolicy {
        guard let policy = MeetingAIOutputLanguagePolicy(configurationValue: value) else {
            throw ValidationError(
                "Invalid value for meeting-ai-output-language: '\(value)'. Use follow-transcript or a Whisper language code such as en, ko, or ja."
            )
        }
        return policy
    }

    static func parseVoiceReturnTriggers(_ value: String) throws -> [String] {
        let rawTriggers = value
            .split(separator: "|", omittingEmptySubsequences: false)
            .map(String.init)
        let triggers = VoiceReturnTriggerPhrases.normalized(rawTriggers)
        guard !triggers.isEmpty else {
            throw ValidationError("Invalid value for voice-return-triggers: '\(value)'. Provide at least one trigger phrase.")
        }
        return triggers
    }

    static func displayVoiceReturnTriggers(_ triggers: [String]) -> String {
        triggers.joined(separator: "|")
    }

    static func parseMeetingArtifactsFolder(_ value: String) throws -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = trimmed.lowercased()
        if lowered == "default" || lowered == "reset" {
            return nil
        }
        guard let normalized = AppPaths.normalizedMeetingArtifactsFolder(trimmed),
              (normalized as NSString).isAbsolutePath
        else {
            throw ValidationError("Invalid value for meeting-artifacts-folder: '\(value)'. Use an absolute path, ~/path, or default.")
        }
        return normalized
    }

    static func parseMeetingHookPath(_ value: String) throws -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = trimmed.lowercased()
        if lowered == "none" || lowered == "off" || lowered == "default" || lowered == "reset" {
            return nil
        }
        guard let normalized = MeetingAutomationHookConfiguration.normalizedExecutablePath(trimmed) else {
            throw ValidationError("Invalid value for meeting-hook-path: '\(value)'. Use an absolute executable path, ~/path, or none.")
        }
        return normalized
    }

    static func parseMeetingHookTimeout(_ value: String) throws -> TimeInterval {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let seconds = Double(trimmed),
              seconds >= MeetingAutomationHookConfiguration.minimumTimeoutSeconds,
              seconds <= MeetingAutomationHookConfiguration.maximumTimeoutSeconds
        else {
            throw ValidationError("Invalid value for meeting-hook-timeout: '\(value)'. Use seconds from 1 to 300.")
        }
        return seconds
    }

    static func displayTimeout(_ value: TimeInterval) -> String {
        value.rounded(.towardZero) == value ? String(Int(value)) : String(value)
    }

    private static func unknownKeyError(_ key: String) -> ValidationError {
        ValidationError("Unknown config key: '\(key)'. Supported: \(ConfigCommand.supportedKeys.joined(separator: ", ")).")
    }
}

private struct ConfigKeyValue: Encodable {
    let key: String
    let value: String
}

private func printResult(key: String, value: String, json: Bool) throws {
    if json {
        try printJSON(ConfigKeyValue(key: key, value: value))
    } else {
        print(value)
    }
}
