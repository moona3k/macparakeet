import ArgumentParser
import Darwin
import Foundation
import MacParakeetCore

let cliValidationMisuseExitCode = ExitCode(2)

struct CLIJSONEnvelopeExit: Error {
    let exitCode: ExitCode
    let originalError: Error
}

/// CLI-local alias for `AppPaths.appDefaults(bundleIdentifier:)`, kept so the
/// existing call sites across `Sources/CLI/Commands/` don't need to name
/// the `AppPaths` type at every use.
func macParakeetAppDefaults(
    bundleIdentifier: String? = Bundle.main.bundleIdentifier
) -> UserDefaults {
    AppPaths.appDefaults(bundleIdentifier: bundleIdentifier)
}

func currentMeetingAIOutputLanguagePolicy(
    defaults: UserDefaults = macParakeetAppDefaults()
) -> MeetingAIOutputLanguagePolicy {
    MeetingAIOutputLanguagePolicy.current(defaults: defaults)
}

/// Pair the shared-domain provider store with a LocalCLIConfigStore opened on
/// the GUI's preferences suite. Its bare initializer uses .standard, which is
/// a different domain in the standalone CLI. Tests inject both stores explicitly.
func makeSharedLLMContextResolver(
    defaults: UserDefaults = macParakeetAppDefaults(),
    configStore: any LLMConfigStoreProtocol = LLMConfigStore()
) -> StoredLLMExecutionContextResolver {
    StoredLLMExecutionContextResolver(
        configStore: configStore,
        cliConfigStore: LocalCLIConfigStore(defaults: defaults)
    )
}

func makeSharedLLMService(
    defaults: UserDefaults = macParakeetAppDefaults()
) -> LLMService {
    LLMService(contextResolver: makeSharedLLMContextResolver(defaults: defaults))
}

func validateCLISpeechEngineMemoryRequirement(
    for engine: SpeechEnginePreference,
    cohereModelVariant: CohereModelVariant = SpeechEnginePreference.defaultCohereModelVariant,
    physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
) throws {
    guard let status = SpeechEngineCapabilityRegistry.memoryRequirementStatus(
        for: engine,
        cohereModelVariant: cohereModelVariant,
        physicalMemoryBytes: physicalMemoryBytes
    ), !status.isSatisfied else {
        return
    }
    throw ValidationError(
        status.insufficientMemoryMessage
            ?? "\(status.modelName) cannot run on this Mac because it does not meet the memory requirement."
    )
}

func expandTilde(_ path: String) -> String {
    (path as NSString).expandingTildeInPath
}

// MARK: - Database Path Resolution

func resolvedDatabasePath(_ database: String?) -> String {
    let opt = database?.trimmingCharacters(in: .whitespacesAndNewlines)
    if let opt, !opt.isEmpty {
        let resolved = expandTilde(opt)
        let dir = URL(fileURLWithPath: resolved).deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return resolved
    }
    return AppPaths.databasePath
}

func makeDatabaseManager(database: String?) throws -> DatabaseManager {
    try AppPaths.ensureDirectories()
    return try DatabaseManager(path: resolvedDatabasePath(database))
}

func validateJSONEnvelopeFlags(json: Bool, envelope: Bool) throws {
    if json && envelope {
        throw ValidationError("--json and --envelope are mutually exclusive.")
    }
}

// MARK: - Lookup Errors

enum CLILookupError: Error, LocalizedError {
    case notFound(String)
    case ambiguous(String)
    case emptyID
    case shortUUIDPrefix(minimumLength: Int)

    var errorDescription: String? {
        switch self {
        case .notFound(let msg): return msg
        case .ambiguous(let msg): return msg
        case .emptyID: return "ID must not be empty."
        case .shortUUIDPrefix(let minimumLength):
            return "UUID prefixes must be at least \(minimumLength) characters."
        }
    }
}

enum CLIInputError: Error, LocalizedError {
    case empty
    case invalidEncoding

    var errorDescription: String? {
        switch self {
        case .empty: return "Input is empty."
        case .invalidEncoding: return "Input must be valid UTF-8."
        }
    }
}

private let minimumUUIDPrefixLength = 4

private func isUUIDPrefixCandidate(_ value: String) -> Bool {
    value.allSatisfy { char in
        char == "-" || char.isHexDigit
    }
}

func uuidPrefixSearchKey(_ value: String) -> String? {
    let lowered = value.lowercased()
    guard lowered.count >= minimumUUIDPrefixLength,
          isUUIDPrefixCandidate(lowered)
    else {
        return nil
    }
    return lowered
}

func shortUUIDPrefixErrorIfApplicable(_ value: String) -> CLILookupError? {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty,
          trimmed.count < minimumUUIDPrefixLength,
          isUUIDPrefixCandidate(trimmed)
    else {
        return nil
    }
    return .shortUUIDPrefix(minimumLength: minimumUUIDPrefixLength)
}

// MARK: - Transcription Lookup (shared by export, delete, favorite, unfavorite)

func findTranscription(id: String, repo: TranscriptionRepository) throws -> Transcription {
    let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
        throw CLILookupError.emptyID
    }

    // Try exact UUID first
    if let uuid = UUID(uuidString: trimmed), let t = try repo.fetch(id: uuid) {
        return t
    }

    let lowered = trimmed.lowercased()
    if let prefix = uuidPrefixSearchKey(trimmed) {
        let matches = try repo.fetchByIDPrefix(prefix)

        if matches.count == 1 { return matches[0] }
        if matches.count > 1 {
            throw CLILookupError.ambiguous("Multiple transcriptions match '\(trimmed)'. Be more specific.")
        }
    }

    let nameMatches = try repo.fetchByFileName(lowered)
    if nameMatches.count == 1 { return nameMatches[0] }
    if nameMatches.count > 1 {
        throw CLILookupError.ambiguous("Multiple transcriptions named '\(trimmed)'. Use ID instead.")
    }
    if let error = shortUUIDPrefixErrorIfApplicable(trimmed) { throw error }

    throw CLILookupError.notFound("No transcription matching '\(trimmed)'")
}

func findMeeting(idOrName: String, repo: TranscriptionRepository) throws -> Transcription {
    let trimmed = idOrName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { throw CLILookupError.emptyID }

    if let uuid = UUID(uuidString: trimmed),
       let transcription = try repo.fetch(id: uuid),
       transcription.sourceType == .meeting {
        return transcription
    }

    if let prefix = uuidPrefixSearchKey(trimmed) {
        let prefixMatches = try repo.fetchBySourceType(.meeting, idPrefix: prefix)
        if prefixMatches.count == 1 { return prefixMatches[0] }
        if prefixMatches.count > 1 {
            throw CLILookupError.ambiguous("Multiple meetings match '\(trimmed)'. Be more specific.")
        }
    }

    let nameMatches = try repo.fetchBySourceType(.meeting, fileName: trimmed)
    if nameMatches.count == 1 { return nameMatches[0] }
    if nameMatches.count > 1 {
        throw CLILookupError.ambiguous("Multiple meetings named '\(trimmed)'. Use ID instead.")
    }
    if let error = shortUUIDPrefixErrorIfApplicable(trimmed) { throw error }

    throw CLILookupError.notFound("No meeting matching '\(trimmed)'")
}

// MARK: - Dictation Lookup

func findDictation(id: String, repo: DictationRepository) throws -> Dictation {
    let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
        throw CLILookupError.emptyID
    }

    if let uuid = UUID(uuidString: trimmed), let d = try repo.fetch(id: uuid) {
        return d
    }

    guard let prefix = uuidPrefixSearchKey(trimmed) else {
        throw shortUUIDPrefixErrorIfApplicable(trimmed) ?? CLILookupError.notFound("No dictation matching '\(trimmed)'")
    }

    let all = try repo.fetchAll()
    let matches = all.filter { $0.id.uuidString.lowercased().hasPrefix(prefix) }

    guard let match = matches.first else {
        throw CLILookupError.notFound("No dictation matching '\(trimmed)'")
    }
    guard matches.count == 1 else {
        throw CLILookupError.ambiguous("Multiple dictations match '\(trimmed)'. Be more specific.")
    }
    return match
}

// MARK: - Prompt Lookup

/// Resolves a prompt by exact UUID, UUID prefix, or case-insensitive name.
/// Names are checked only when no UUID-prefix match was found, so an ambiguous
/// prefix surfaces as such instead of silently falling through to a name match.
func findPrompt(
    idOrName: String,
    repo: PromptRepository,
    category: Prompt.Category? = .result,
    categories: [Prompt.Category]? = nil
) throws -> Prompt {
    let trimmed = idOrName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { throw CLILookupError.emptyID }

    if let uuid = UUID(uuidString: trimmed),
       let prompt = try repo.fetch(id: uuid),
       categories?.contains(prompt.category) ?? (category == nil || prompt.category == category) {
        return prompt
    }

    let all = try repo.fetchAll().filter {
        categories?.contains($0.category) ?? (category == nil || $0.category == category)
    }
    let lowered = trimmed.lowercased()

    if let prefix = uuidPrefixSearchKey(trimmed) {
        let prefixMatches = all.filter { $0.id.uuidString.lowercased().hasPrefix(prefix) }
        if prefixMatches.count == 1 { return prefixMatches[0] }
        if prefixMatches.count > 1 {
            throw CLILookupError.ambiguous("Multiple prompts match '\(trimmed)' as ID prefix. Be more specific.")
        }
    }

    let nameMatches = all.filter { $0.name.lowercased() == lowered }
    if nameMatches.count == 1 { return nameMatches[0] }
    if nameMatches.count > 1 {
        throw CLILookupError.ambiguous("Multiple prompts named '\(trimmed)'. Use ID instead.")
    }
    if let error = shortUUIDPrefixErrorIfApplicable(trimmed) { throw error }

    throw CLILookupError.notFound("No prompt matching '\(trimmed)'")
}

// MARK: - JSON Output

/// Single source of truth for CLI JSON output. Matches the convention established
/// by `calendar upcoming --json`: ISO-8601 dates, sorted keys, pretty-printed.
let cliJSONEncoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    return encoder
}()

func printJSON<T: Encodable>(_ value: T) throws {
    let data = try cliJSONEncoder.encode(value)
    if let s = String(data: data, encoding: .utf8) {
        print(s)
    }
}

/// Write a status / progress message to stderr so it doesn't pollute stdout
/// for callers piping `--json` output to `jq`, scripts, or skill manifests.
/// Append a trailing newline.
func printErr(_ s: String) {
    try? FileHandle.standardError.write(contentsOf: Data((s + "\n").utf8))
}

/// Some native model runtimes write diagnostics directly to the process stdout
/// file descriptor, bypassing Swift logging. Keep those diagnostics off the
/// CLI payload channel while long-running model work executes.
///
/// - Important: This helper redirects process-wide `STDOUT_FILENO` and is not
///   thread-safe. Only wrap work that does not intentionally write stdout
///   payloads; emit machine-readable CLI output after this helper returns.
func withStandardOutputRedirectedToStandardError<T>(
    _ operation: () async throws -> T
) async throws -> T {
    fflush(stdout)
    let originalStdout = dup(STDOUT_FILENO)
    guard originalStdout >= 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    let fdFlags = fcntl(originalStdout, F_GETFD)
    guard fdFlags >= 0, fcntl(originalStdout, F_SETFD, fdFlags | FD_CLOEXEC) >= 0 else {
        let cloexecErrno = errno
        close(originalStdout)
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(cloexecErrno))
    }

    var restored = false
    func restoreStdout() throws {
        guard !restored else { return }
        restored = true
        fflush(stdout)
        defer { close(originalStdout) }
        guard dup2(originalStdout, STDOUT_FILENO) >= 0 else {
            let restoreErrno = errno
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(restoreErrno))
        }
    }

    guard dup2(STDERR_FILENO, STDOUT_FILENO) >= 0 else {
        let redirectErrno = errno
        close(originalStdout)
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(redirectErrno))
    }

    do {
        let result = try await operation()
        try restoreStdout()
        return result
    } catch {
        // Prefer the operation error if restoration also fails; callers need
        // the underlying command failure.
        do {
            try restoreStdout()
        } catch let restoreError {
            let message = "Warning: stdout restoration failed: \(restoreError.localizedDescription)"
            printErr(message)
        }
        throw error
    }
}

// MARK: - Failure envelope (--json contract)

/// Public failure envelope emitted to stdout when a `--json` command fails.
/// Pairs with the success envelopes (`LLMResult`, `LLMTestConnectionResult`,
/// etc.) after argument parsing succeeds. Downstream agents parsing executed
/// `--json` commands see one of two JSON shapes: an `ok: true` success object
/// or this `ok: false` failure object. Either way, the exit code is the
/// source of truth for branching; the envelope is the source of truth for
/// *why* it failed.
public struct CLIErrorEnvelope: Encodable {
    public let ok: Bool   // always false
    public let error: String
    public let errorType: String
    public let fix: String?
    public let meta: CLIEnvelopeMeta?

    public init(
        ok: Bool,
        error: String,
        errorType: String,
        fix: String? = nil,
        meta: CLIEnvelopeMeta? = nil
    ) {
        self.ok = ok
        self.error = error
        self.errorType = errorType
        self.fix = fix
        self.meta = meta
    }
}

public struct CLIEnvelopeMeta: Encodable {
    public let schemaVersion: Int
    public let generatedAt: Date
    public let warnings: [String]

    public init(
        schemaVersion: Int = 1,
        generatedAt: Date = Date(),
        warnings: [String] = []
    ) {
        self.schemaVersion = schemaVersion
        self.generatedAt = generatedAt
        self.warnings = warnings
    }
}

public struct CLISuccessEnvelope<T: Encodable>: Encodable {
    public let ok: Bool
    public let command: String
    public let data: T
    public let meta: CLIEnvelopeMeta

    public init(
        command: String,
        data: T,
        meta: CLIEnvelopeMeta = CLIEnvelopeMeta()
    ) {
        self.ok = true
        self.command = command
        self.data = data
        self.meta = meta
    }
}

/// Stable, low-cardinality string keys for the `errorType` field. Picking
/// readable strings (over an enum surfaced as int) so the contract stays
/// usable from `jq`, shell scripts, and skill manifests.
enum CLIErrorType {
    static let auth = "auth"
    static let config = "config"
    static let connection = "connection"
    static let conflict = "conflict"
    static let context = "context"
    static let importSchema = "import_schema"
    static let inputEmpty = "input_empty"
    static let inputMissing = "input_missing"
    static let invalidResponse = "invalid_response"
    static let lookup = "lookup"
    static let model = "model"
    static let provider = "provider"
    static let rateLimit = "rate_limit"
    static let runtime = "runtime"
    static let streaming = "streaming"
    static let timeout = "timeout"
    static let truncated = "truncated"
    static let validation = "validation"

    static func key(for error: Error) -> String {
        if let importError = error as? VocabularyImportExportService.ImportError {
            switch importError {
            case .invalidSchema, .unsupportedVersion, .decodingFailed, .invalidEntry:
                return importSchema
            case .emptyReplaceAll:
                return inputEmpty
            case .stalePreview:
                return conflict
            case .ioFailed:
                return runtime
            }
        }
        if let importError = error as? MeetingImportError {
            switch importError {
            case .invalidSource, .unsupportedFormat, .blankTitle:
                return validation
            case .invalidAudio:
                return runtime
            }
        }
        if let llm = error as? LLMError {
            switch llm {
            case .notConfigured: return config
            case .connectionFailed: return connection
            case .requestTimedOut: return timeout
            case .authenticationFailed: return auth
            case .rateLimited: return rateLimit
            case .modelNotFound, .invalidModelOverride: return model
            case .contextTooLong: return context
            case .contentFiltered: return provider
            case .formatterTruncated, .formatterEmptyResponse: return truncated
            case .providerError: return provider
            case .streamingError: return streaming
            case .invalidResponse: return invalidResponse
            case .cliError: return runtime
            }
        }
        if error is MeetingClassificationRepositoryError { return validation }
        if error is MeetingCorrectionCLIError { return validation }
        if error is MeetingResultEditCLIError { return conflict }
        if let correction = error as? SpeakerCorrectionServiceError {
            switch correction {
            case .conflict:
                return conflict
            case .transcriptionNotFound:
                return lookup
            case .invalidCommand(.invalidText):
                return inputEmpty
            case .malformedHistory:
                return runtime
            case .transcriptionIncomplete, .timingsRequired, .durableSegmentsRequired,
                .untimedTranscriptEdit, .invalidCommand, .nothingToUndo, .nothingToRedo:
                return validation
            }
        }
        if let collection = error as? PromptCollectionRepositoryError {
            switch collection {
            case .collectionNotFound:
                return lookup
            case .emptyName, .duplicateName, .invalidOrder:
                return validation
            }
        }
        if error is CLILookupError { return lookup }
        if let input = error as? CLIInputError {
            switch input {
            case .empty: return inputEmpty
            case .invalidEncoding: return validation
            }
        }
        if let transforms = error as? CLITransformsError {
            return transforms.errorType
        }
        if let history = error as? CLITransformHistoryError {
            switch history {
            case .notFound, .ambiguous: return lookup
            case .invalidPrefix:        return validation
            case .deleteFailed:         return runtime
            }
        }
        if let qpe = error as? QuickPromptCLIError {
            switch qpe {
            case .cannotDeleteBuiltIn: return validation
            case .deleteFailed:        return runtime
            case .emptyBody:           return inputEmpty
            case .readFailed:          return inputMissing
            case .writeFailed:         return runtime
            case .importSchemaError:   return importSchema
            case .importCancelled:     return validation
            }
        }
        if let cli = error as? CLIError {
            switch cli {
            case .fileNotFound:
                return inputMissing
            case .unsupportedFormat:
                return validation
            }
        }
        if let retranscribe = error as? CLIRetranscribeError {
            switch retranscribe {
            case .noRetainedAudio, .missingAudio:
                return inputMissing
            case .ambiguousRecord, .noMatch:
                return lookup
            case .kindMismatch, .dictationDoesNotSupportSpeakerOptions:
                return validation
            }
        }
        // ArgumentParser surfaces `validate()` failures as `ValidationError`.
        // The taxonomy has carried the `validation` value since 1.2.0; map
        // ValidationError to it so downstream agents can branch on user
        // misuse without regexing the human-readable description.
        if error is ValidationError { return validation }
        return runtime
    }
}

extension CLIErrorEnvelope {
    init(error: Error) {
        let message: String
        if let localized = error as? LocalizedError, let description = localized.errorDescription {
            message = description
        } else {
            message = String(describing: error)
        }
        self.init(
            ok: false,
            error: message,
            errorType: CLIErrorType.key(for: error),
            fix: CLIErrorFix.message(for: error),
            meta: CLIEnvelopeMeta()
        )
    }
}

enum CLIErrorFix {
    static func message(for error: Error) -> String? {
        if error is CLILookupError {
            return "List nearby records with the matching command, then retry with a full UUID or longer UUID prefix."
        }
        if let retranscribe = error as? CLIRetranscribeError {
            switch retranscribe {
            case .noRetainedAudio, .missingAudio:
                return "Retained source audio is required. Recreate or re-import the audio, then retry."
            case .ambiguousRecord, .noMatch:
                return "List history records and retry with --kind plus a full UUID or longer UUID prefix."
            case .kindMismatch:
                return "Retry with the record kind shown in the error message."
            case .dictationDoesNotSupportSpeakerOptions:
                return "Remove speaker-detection flags or choose a saved transcription/meeting."
            }
        }
        if let input = error as? CLIInputError {
            switch input {
            case .empty:
                return "Pass non-empty text through the documented flag or stdin path."
            case .invalidEncoding:
                return "Send UTF-8 input."
            }
        }
        if let correction = error as? SpeakerCorrectionServiceError {
            switch correction {
            case .conflict:
                return "Read the latest transcript JSON, then retry with its revision and current segment IDs."
            case .transcriptionNotFound:
                return "List meetings and retry with a full UUID or longer UUID prefix."
            case .malformedHistory:
                return nil
            case .transcriptionIncomplete, .timingsRequired, .durableSegmentsRequired,
                .untimedTranscriptEdit, .invalidCommand, .nothingToUndo, .nothingToRedo:
                return "Read the latest transcript JSON and retry with a supported correction."
            }
        }
        if error is ValidationError {
            return "Run the command with --help and retry with a supported flag combination."
        }
        return nil
    }
}

func printEnvelope<T: Encodable>(
    command: String,
    data: T,
    warnings: [String] = []
) throws {
    try printJSON(CLISuccessEnvelope(
        command: command,
        data: data,
        meta: CLIEnvelopeMeta(warnings: warnings)
    ))
}

/// Wrap a `--json`-aware CLI body. On error: when `json` is true, emit a
/// `CLIErrorEnvelope` on stdout and exit non-zero; otherwise re-throw so
/// the existing plain-text path (printErr / ArgumentParser) handles it.
///
/// Exit code follows the public CLI contract documented in
/// `Sources/CLI/CHANGELOG.md`:
///
/// - `ExitCode.success` and `CleanExit` (e.g. `--help`) pass through.
/// - `ExitCode.*` thrown from the body means the inner code already handled
///   its own user-visible output; pass through unchanged so we don't
///   double-print on the JSON channel.
/// - User-misuse errors (`ValidationError`, `CLIInputError`) exit `2`.
/// - Everything else exits `1` (runtime failure).
///
/// Note: errors thrown during ArgumentParser's parse + `validate()` phase
/// occur *before* `run()` and therefore cannot reach this wrapper. Those
/// surface through ArgumentParser's plain-text stderr path; the JSON
/// envelope contract applies only to errors emitted after argument parsing
/// succeeds.
func emitJSONOrRethrow(json: Bool, _ body: () throws -> Void) throws {
    do {
        try body()
    } catch let exit as ExitCode {
        throw exit
    } catch let cleanExit as CleanExit {
        throw cleanExit
    } catch {
        try rethrowWithOptionalJSONEnvelope(error, json: json)
    }
}

func emitJSONOrRethrow(json: Bool, _ body: () async throws -> Void) async throws {
    do {
        try await body()
    } catch let exit as ExitCode {
        throw exit
    } catch let cleanExit as CleanExit {
        throw cleanExit
    } catch {
        try rethrowWithOptionalJSONEnvelope(error, json: json)
    }
}

private func rethrowWithOptionalJSONEnvelope(_ error: Error, json: Bool) throws {
    guard json else { throw error }
    let envelope = CLIErrorEnvelope(error: error)
    try? printJSON(envelope)
    if isCLIValidationMisuse(error) {
        throw CLIJSONEnvelopeExit(exitCode: cliValidationMisuseExitCode, originalError: error)
    }
    throw CLIJSONEnvelopeExit(exitCode: .failure, originalError: error)
}

func isCLIValidationMisuse(_ error: Error) -> Bool {
    if let importError = error as? VocabularyImportExportService.ImportError {
        switch importError {
        case .invalidSchema, .unsupportedVersion, .decodingFailed, .invalidEntry,
            .emptyReplaceAll:
            return true
        case .ioFailed, .stalePreview:
            return false
        }
    }
    if let importError = error as? MeetingImportError {
        switch importError {
        case .invalidSource, .unsupportedFormat, .blankTitle:
            return true
        case .invalidAudio:
            return false
        }
    }
    if error is ValidationError || error is CLIInputError {
        return true
    }
    if error is MeetingClassificationRepositoryError {
        return true
    }
    if error is MeetingCorrectionCLIError {
        return true
    }
    if let correction = error as? SpeakerCorrectionServiceError {
        switch correction {
        case .conflict, .transcriptionNotFound, .malformedHistory:
            return false
        case .transcriptionIncomplete, .timingsRequired, .durableSegmentsRequired,
            .untimedTranscriptEdit, .invalidCommand, .nothingToUndo, .nothingToRedo:
            return true
        }
    }
    if let collection = error as? PromptCollectionRepositoryError {
        switch collection {
        case .emptyName, .duplicateName, .invalidOrder:
            return true
        case .collectionNotFound:
            return false
        }
    }
    if let transforms = error as? CLITransformsError, transforms.isValidationMisuse {
        return true
    }
    if let history = error as? CLITransformHistoryError, case .invalidPrefix = history {
        return true
    }
    if let retranscribe = error as? CLIRetranscribeError, retranscribe.isValidationMisuse {
        return true
    }
    return false
}
