import CTranscribe
import Foundation

/// Thin Swift ownership wrapper over transcribe.cpp's C API. Only the offline
/// ASR surface MacParakeet needs is exposed: open a GGUF model, run one 16 kHz
/// mono utterance, read text + word timings, close.
///
/// transcribe.cpp models must be freed before the process exits (a live Metal
/// model aborts in ggml's static destructor), so every open session is tracked
/// and `atexit` closes whatever the runtime did not unload explicitly.
final class OpenRambleModel: @unchecked Sendable {
    struct Word: Equatable, Sendable {
        let text: String
        let startMs: Int
        let endMs: Int
        let confidence: Double
    }

    struct Transcript: Equatable, Sendable {
        let text: String
        let language: String?
        let words: [Word]
    }

    private let handle: OpaquePointer
    private let computeLock = NSLock()
    private var closed = false

    init(path: String) throws {
        var out: OpaquePointer?
        let status = path.withCString { transcribe_open($0, nil, nil, &out) }
        guard status == TRANSCRIBE_OK, let out else {
            throw OpenRambleError.load(status: status, path: path)
        }
        handle = out
        OpenRambleLiveModels.register(self)
    }

    deinit {
        close()
    }

    func close() {
        computeLock.lock()
        defer { computeLock.unlock() }
        guard !closed else { return }
        closed = true
        guard OpenRambleLiveModels.unregister(self) else { return }
        transcribe_session_free(handle)
    }

    func run(pcm: [Float]) throws -> Transcript {
        guard !pcm.isEmpty else {
            throw OpenRambleError.emptyAudio
        }
        guard pcm.count <= Int32.max else {
            throw OpenRambleError.audioTooLong(samples: pcm.count)
        }
        computeLock.lock()
        defer { computeLock.unlock() }
        guard !closed else { throw OpenRambleError.closed }

        var params = transcribe_run_params()
        transcribe_run_params_init(&params)
        params.timestamps = TRANSCRIBE_TIMESTAMPS_WORD
        let status = pcm.withUnsafeBufferPointer {
            transcribe_run(handle, $0.baseAddress, Int32($0.count), &params)
        }
        guard status == TRANSCRIBE_OK else {
            throw OpenRambleError.run(status: status)
        }

        let text = transcribe_full_text(handle).map { String(cString: $0) } ?? ""
        let language = transcribe_detected_language(handle).map { String(cString: $0) }
        var words: [Word] = []
        words.reserveCapacity(max(0, Int(transcribe_n_words(handle))))
        for index in 0..<Int(transcribe_n_words(handle)) {
            var raw = transcribe_word()
            transcribe_word_init(&raw)
            guard transcribe_get_word(handle, Int32(index), &raw) == TRANSCRIBE_OK,
                let text = raw.text
            else { continue }
            words.append(
                Word(
                    text: String(cString: text),
                    startMs: Int(raw.t0_ms),
                    endMs: Int(raw.t1_ms),
                    confidence: tokenConfidence(firstToken: raw.first_token, count: raw.n_tokens)
                )
            )
        }
        return Transcript(text: text, language: language, words: words)
    }

    /// Average the transducer's per-token probability across one word. Rows
    /// without a probability report NaN; those are skipped.
    private func tokenConfidence(firstToken: Int32, count: Int32) -> Double {
        guard count > 0 else { return 0 }
        var total = 0.0
        var scored = 0
        for offset in 0..<Int(count) {
            var raw = transcribe_token()
            transcribe_token_init(&raw)
            guard transcribe_get_token(handle, firstToken + Int32(offset), &raw) == TRANSCRIBE_OK,
                raw.p.isFinite
            else { continue }
            total += Double(raw.p)
            scored += 1
        }
        // Unscored words must not look like the least confident ones: meeting
        // dedupe drops low-confidence mic runs, so 1.0 is the neutral fallback.
        return scored > 0 ? total / Double(scored) : 1
    }
}

enum OpenRambleError: Error, LocalizedError, Equatable {
    case load(status: transcribe_status, path: String)
    case run(status: transcribe_status)
    case emptyAudio
    case audioTooLong(samples: Int)
    case closed

    var errorDescription: String? {
        switch self {
        case .load(let status, let path):
            return "OpenRamble could not load \(path): \(Self.statusText(status))"
        case .run(let status):
            return "OpenRamble transcription failed: \(Self.statusText(status))"
        case .emptyAudio:
            return "OpenRamble received empty audio"
        case .audioTooLong(let samples):
            return "OpenRamble cannot process \(samples) samples in one run"
        case .closed:
            return "OpenRamble model was closed"
        }
    }

    private static func statusText(_ status: transcribe_status) -> String {
        String(cString: transcribe_status_string(Int32(bitPattern: status.rawValue)))
    }
}

/// Process-wide registry of live transcribe.cpp sessions. `transcribe_open`
/// makes the session own its model, so closing the session releases both. The
/// exit handler goes through `close()` so it waits for an in-flight run
/// instead of freeing a session the runtime is still using.
private enum OpenRambleLiveModels {
    private final class WeakModel {
        weak var value: OpenRambleModel?
        init(_ value: OpenRambleModel) { self.value = value }
    }

    nonisolated(unsafe) private static var models: [ObjectIdentifier: WeakModel] = [:]
    private static let lock = NSLock()
    private static let installExitHandler: Void = {
        atexit {
            let live: [OpenRambleModel] = OpenRambleLiveModels.lock.withLock {
                OpenRambleLiveModels.models.values.compactMap(\.value)
            }
            for model in live { model.close() }
        }
    }()

    static func register(_ model: OpenRambleModel) {
        _ = installExitHandler
        _ = lock.withLock { models[ObjectIdentifier(model)] = WeakModel(model) }
    }

    /// Returns false when the model was already closed elsewhere.
    static func unregister(_ model: OpenRambleModel) -> Bool {
        lock.withLock { models.removeValue(forKey: ObjectIdentifier(model)) != nil }
    }
}
