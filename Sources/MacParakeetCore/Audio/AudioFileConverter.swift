import Foundation
import os

public protocol AudioFileConverting: Sendable {
    func convert(fileURL: URL) async throws -> URL
    func convert(fileURL: URL, audioTrackOrdinal: Int?) async throws -> URL
    func mixToM4A(
        inputURLs: [URL],
        outputURL: URL,
        sourceAlignment: MeetingSourceAlignment?
    ) async throws
}

public extension AudioFileConverting {
    func convert(fileURL: URL, audioTrackOrdinal: Int?) async throws -> URL {
        guard audioTrackOrdinal == nil else {
            throw AudioProcessorError.conversionFailed(
                "This audio converter cannot select an embedded audio track."
            )
        }
        return try await convert(fileURL: fileURL)
    }

    func mixToM4A(inputURLs: [URL], outputURL: URL) async throws {
        try await mixToM4A(inputURLs: inputURLs, outputURL: outputURL, sourceAlignment: nil)
    }
}

/// Converts audio/video files to 16kHz mono WAV using FFmpeg subprocess.
public final class AudioFileConverter: AudioFileConverting, Sendable {
    public init() {}

    /// Static per-source gains applied when building the stereo meeting playback.
    /// The raw sources are never modified; only `meeting-playback.m4a` is leveled.
    public struct PlaybackGains: Sendable, Equatable {
        public static let unity = PlaybackGains(microphoneDb: 0, systemDb: 0)

        /// Gap below which the sources already sound balanced enough to leave alone.
        static let deadbandDb = 2.0
        /// Cap on the boost, because gain raises the room noise of a quiet
        /// microphone together with its speech. 24 dB closes most of a built-in
        /// microphone's gap without turning its noise floor into the loudest thing.
        static let maxBoostDb = 24.0

        public let microphoneDb: Double
        public let systemDb: Double

        public init(microphoneDb: Double, systemDb: Double) {
            self.microphoneDb = microphoneDb
            self.systemDb = systemDb
        }

        /// Boosts only the quieter source toward the louder one. Loudness is the
        /// gated integrated loudness (LUFS) of each raw source, so silence between
        /// phrases does not count as level. A missing measurement means no gain.
        public static func matching(
            microphoneLUFS: Double?,
            systemLUFS: Double?
        ) -> PlaybackGains {
            guard let microphoneLUFS, let systemLUFS,
                microphoneLUFS.isFinite, systemLUFS.isFinite
            else { return .unity }
            let gap = systemLUFS - microphoneLUFS
            guard abs(gap) > deadbandDb else { return .unity }
            let boost = min(abs(gap), maxBoostDb)
            return gap > 0
                ? PlaybackGains(microphoneDb: boost, systemDb: 0)
                : PlaybackGains(microphoneDb: 0, systemDb: boost)
        }
    }

    /// Supported audio extensions
    public static let supportedAudioExtensions: Set<String> = [
        "mp3", "wav", "m4a", "flac", "ogg", "opus"
    ]

    /// Supported video extensions (audio will be extracted)
    public static let supportedVideoExtensions: Set<String> = [
        "mp4", "mov", "mkv", "webm", "avi"
    ]

    /// All supported extensions
    public static var supportedExtensions: Set<String> {
        supportedAudioExtensions.union(supportedVideoExtensions)
    }

    /// Check if a file extension is supported
    public static func isSupported(extension ext: String) -> Bool {
        supportedExtensions.contains(ext.lowercased())
    }

    /// Convert any supported audio/video file to 16kHz mono WAV.
    /// Returns the path to the converted WAV file in the temp directory.
    public func convert(fileURL: URL) async throws -> URL {
        try await convert(fileURL: fileURL, audioTrackOrdinal: nil)
    }

    /// Convert an explicitly selected zero-based audio-stream ordinal.
    public func convert(fileURL: URL, audioTrackOrdinal: Int?) async throws -> URL {
        let ext = fileURL.pathExtension.lowercased()
        guard Self.isSupported(extension: ext) else {
            throw AudioProcessorError.unsupportedFormat(ext)
        }

        let tempDir = try ensureTempDir()
        let primaryPath = try findFFmpeg()

        do {
            return try await runFFmpegConversion(
                ffmpegPath: primaryPath,
                inputURL: fileURL,
                tempDir: tempDir,
                audioTrackOrdinal: audioTrackOrdinal
            )
        } catch let error as AudioProcessorError {
            // If the bundled FFmpeg failed due to dyld (e.g., Team ID mismatch after
            // code signing), try the system FFmpeg from PATH as a fallback.
            guard case .conversionFailed(let reason) = error,
                  reason.contains("dyld") || reason.contains("Library not loaded"),
                  let fallbackPath = BinaryBootstrap.findSystemFFmpeg(),
                  fallbackPath != primaryPath
            else { throw error }

            return try await runFFmpegConversion(
                ffmpegPath: fallbackPath,
                inputURL: fileURL,
                tempDir: tempDir,
                audioTrackOrdinal: audioTrackOrdinal
            )
        }
    }

    /// Produce a final meeting M4A from one or more source tracks.
    /// For mic+system dual input, preserve channel separation as stereo:
    /// channel 1 = microphone, channel 2 = system.
    /// For single-input sessions, output a mono AAC file.
    public func mixToM4A(
        inputURLs: [URL],
        outputURL: URL,
        sourceAlignment: MeetingSourceAlignment? = nil
    ) async throws {
        guard !inputURLs.isEmpty else {
            throw AudioProcessorError.conversionFailed("No audio files to mix")
        }

        let primaryPath = try findFFmpeg()

        do {
            try await runFFmpegMix(
                ffmpegPath: primaryPath,
                inputURLs: inputURLs,
                outputURL: outputURL,
                sourceAlignment: sourceAlignment
            )
        } catch let error as AudioProcessorError {
            guard case .conversionFailed(let reason) = error,
                  reason.contains("dyld") || reason.contains("Library not loaded"),
                  let fallbackPath = BinaryBootstrap.findSystemFFmpeg(),
                  fallbackPath != primaryPath
            else { throw error }

            try await runFFmpegMix(
                ffmpegPath: fallbackPath,
                inputURLs: inputURLs,
                outputURL: outputURL,
                sourceAlignment: sourceAlignment
            )
        }
    }

    /// Build the FFmpeg command arguments (useful for testing)
    public func ffmpegArguments(
        inputPath: String,
        outputPath: String,
        audioTrackOrdinal: Int? = nil
    ) -> [String] {
        var arguments = [
            "-nostdin",
            "-i", inputPath,
        ]
        if let audioTrackOrdinal {
            arguments.append(contentsOf: ["-map", "0:a:\(audioTrackOrdinal)"])
        }
        arguments.append(contentsOf: [
            "-ar", "16000",
            "-ac", "1",
            "-f", "wav",
            "-acodec", "pcm_f32le",
            "-y",
            outputPath,
        ])
        return arguments
    }

    public func ffmpegMixArguments(
        inputPaths: [String],
        outputPath: String,
        sourceAlignment: MeetingSourceAlignment? = nil,
        playbackGains: PlaybackGains = .unity
    ) -> [String] {
        var args = ["-nostdin"]
        for inputPath in inputPaths {
            args.append(contentsOf: ["-i", inputPath])
        }

        let outputArgs: [String]
        if inputPaths.count == 2 {
            let microphoneDelayMs = max(0, sourceAlignment?.microphone?.startOffsetMs ?? 0)
            let systemDelayMs = max(0, sourceAlignment?.system?.startOffsetMs ?? 0)
            args.append(contentsOf: [
                "-filter_complex",
                dualSourceMixFilter(
                    microphoneDelayMs: microphoneDelayMs,
                    systemDelayMs: systemDelayMs,
                    playbackGains: playbackGains
                ),
                "-map", "[a]"
            ])
            outputArgs = [
                "-ar", "48000",
                "-ac", "2",
                "-c:a", "aac",
                "-b:a", "128k",
            ]
        } else if inputPaths.count > 2 {
            let inputRefs = inputPaths.indices.map { "[\($0):a]" }.joined()
            args.append(contentsOf: [
                "-filter_complex",
                "\(inputRefs)amix=inputs=\(inputPaths.count):duration=longest:normalize=1",
            ])
            outputArgs = [
                "-ar", "16000",
                "-ac", "1",
                "-c:a", "aac",
                "-b:a", "64k",
            ]
        } else {
            args.append(contentsOf: ["-map", "0:a:0", "-vn"])
            outputArgs = [
                "-ar", "16000",
                "-ac", "1",
                "-c:a", "aac",
                "-b:a", "64k",
            ]
        }

        args.append(contentsOf: outputArgs + [
            "-y", outputPath,
        ])
        return args
    }

    private func dualSourceMixFilter(
        microphoneDelayMs: Int,
        systemDelayMs: Int,
        playbackGains: PlaybackGains
    ) -> String {
        [
            "[0:a]\(gainStage(playbackGains.microphoneDb))pan=stereo|c0=c0|c1=0*c0,adelay=\(stereoDelay(microphoneDelayMs))[a0]",
            "[1:a]\(gainStage(playbackGains.systemDb))pan=stereo|c0=0*c0|c1=c0,adelay=\(stereoDelay(systemDelayMs))[a1]",
            "[a0][a1]amix=inputs=2:duration=longest:normalize=0[a]",
        ]
        .joined(separator: ";")
    }

    /// Static gain followed by a limiter so a boosted quiet source cannot clip.
    /// `latency=1` compensates the limiter's 5 ms lookahead, which would
    /// otherwise shift only the boosted channel against the other and drop its
    /// buffered tail. Empty at unity, which keeps the filter graph identical to
    /// the unleveled mix.
    private func gainStage(_ gainDb: Double) -> String {
        guard gainDb > 0 else { return "" }
        return "volume=\(String(format: "%.1f", gainDb))dB,alimiter=limit=0.95:level=disabled:latency=1,"
    }

    private func stereoDelay(_ delayMs: Int) -> String {
        "\(delayMs)|\(delayMs)"
    }

    // MARK: - Private

    private func runFFmpegConversion(
        ffmpegPath: String,
        inputURL: URL,
        tempDir: URL,
        audioTrackOrdinal: Int?
    ) async throws -> URL {
        if let audioTrackOrdinal, audioTrackOrdinal < 0 {
            throw AudioProcessorError.conversionFailed("Audio-track number must be positive.")
        }
        let outputURL = tempDir.appendingPathComponent("\(UUID().uuidString).wav")

        // The output WAV is owned by the caller on success (returned URL). On
        // any failure path -- non-zero exit, timeout, cancellation, thrown
        // pre-condition -- the partially-written file is ours to clean up so
        // it doesn't accumulate in $TMPDIR/macparakeet/. Track success
        // explicitly; the defer fires for every non-success exit.
        var succeeded = false
        defer {
            if !succeeded {
                try? FileManager.default.removeItem(at: outputURL)
            }
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpegPath)
        process.arguments = ffmpegArguments(
            inputPath: inputURL.path,
            outputPath: outputURL.path,
            audioTrackOrdinal: audioTrackOrdinal
        )

        // Use temp file for stderr to avoid pipe buffer deadlock on long files.
        // ffmpeg writes verbose progress to stderr; if it exceeds the 64KB pipe
        // buffer, both ffmpeg and waitUntilExit() block permanently.
        let stderrURL = tempDir.appendingPathComponent("ffmpeg-stderr-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: stderrURL) }
        FileManager.default.createFile(atPath: stderrURL.path, contents: Data())
        let stderrHandle = try FileHandle(forWritingTo: stderrURL)
        defer { stderrHandle.closeFile() }

        process.standardOutput = FileHandle.nullDevice
        process.standardError = stderrHandle

        try await runProcessAndWait(process, timeout: 600)

        if process.terminationStatus != 0 {
            stderrHandle.synchronizeFile()
            let stderrStr = (try? String(contentsOf: stderrURL, encoding: .utf8)) ?? "Unknown error"
            throw AudioProcessorError.conversionFailed(Self.tailForError(stderrStr))
        }

        succeeded = true
        return outputURL
    }

    private func runFFmpegMix(
        ffmpegPath: String,
        inputURLs: [URL],
        outputURL: URL,
        sourceAlignment: MeetingSourceAlignment?
    ) async throws {
        // The mix output URL is supplied by the caller, but the contract on
        // failure is "no partial output left behind" -- callers can re-run
        // without first deleting a half-written file. The non-zero-exit path
        // already cleaned up; this defer extends that contract to the timeout
        // and cancellation paths so they behave the same way.
        var succeeded = false
        defer {
            if !succeeded {
                try? FileManager.default.removeItem(at: outputURL)
            }
        }

        let playbackGains = inputURLs.count == 2
            ? try await measuredPlaybackGains(
                ffmpegPath: ffmpegPath,
                microphoneURL: inputURLs[0],
                systemURL: inputURLs[1]
            )
            : .unity

        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpegPath)
        process.arguments = ffmpegMixArguments(
            inputPaths: inputURLs.map(\.path),
            outputPath: outputURL.path,
            sourceAlignment: sourceAlignment,
            playbackGains: playbackGains
        )

        let tempDir = try ensureTempDir()
        let stderrURL = tempDir.appendingPathComponent("ffmpeg-mix-stderr-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: stderrURL) }
        FileManager.default.createFile(atPath: stderrURL.path, contents: Data())
        let stderrHandle = try FileHandle(forWritingTo: stderrURL)
        defer { stderrHandle.closeFile() }

        process.standardOutput = FileHandle.nullDevice
        process.standardError = stderrHandle

        try await runProcessAndWait(process, timeout: 600)

        if process.terminationStatus != 0 {
            stderrHandle.synchronizeFile()
            let stderrStr = (try? String(contentsOf: stderrURL, encoding: .utf8)) ?? "Unknown error"
            throw AudioProcessorError.conversionFailed(Self.tailForError(stderrStr))
        }

        succeeded = true
    }

    /// Best-effort leveling for the stereo playback: any failure to measure
    /// leaves the mix at unity rather than failing the meeting's finalization.
    private func measuredPlaybackGains(
        ffmpegPath: String,
        microphoneURL: URL,
        systemURL: URL
    ) async throws -> PlaybackGains {
        async let microphone = integratedLoudness(ffmpegPath: ffmpegPath, url: microphoneURL)
        async let system = integratedLoudness(ffmpegPath: ffmpegPath, url: systemURL)
        let (microphoneLUFS, systemLUFS) = try await (microphone, system)
        // A cancelled meeting must not go on to start the mix process.
        try Task.checkCancellation()
        return PlaybackGains.matching(microphoneLUFS: microphoneLUFS, systemLUFS: systemLUFS)
    }

    /// `nil` when the loudness cannot be measured; only cancellation throws.
    private func integratedLoudness(ffmpegPath: String, url: URL) async throws -> Double? {
        guard let tempDir = try? ensureTempDir() else { return nil }
        let stderrURL = tempDir.appendingPathComponent("ffmpeg-loudness-stderr-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: stderrURL) }
        guard FileManager.default.createFile(atPath: stderrURL.path, contents: Data()),
            let stderrHandle = try? FileHandle(forWritingTo: stderrURL)
        else { return nil }
        defer { stderrHandle.closeFile() }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: ffmpegPath)
        process.arguments = Self.loudnessArguments(inputPath: url.path)
        process.standardOutput = FileHandle.nullDevice
        process.standardError = stderrHandle
        do {
            try await runProcessAndWait(process, timeout: 120)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
        try Task.checkCancellation()
        guard process.terminationStatus == 0 else { return nil }
        stderrHandle.synchronizeFile()
        let output = (try? String(contentsOf: stderrURL, encoding: .utf8)) ?? ""
        return Self.parseIntegratedLoudness(output)
    }

    /// `ebur128`'s absolute gate: with no block above it the filter reports this floor.
    static let absoluteGateLUFS = -70.0

    static func loudnessArguments(inputPath: String) -> [String] {
        ["-nostdin", "-hide_banner", "-i", inputPath, "-vn", "-af", "ebur128=framelog=quiet", "-f", "null", "-"]
    }

    /// Reads the integrated loudness (`I:`) from the final `Summary:` block of
    /// FFmpeg's `ebur128` filter. `nil` when no block passed the absolute gate
    /// (it then reports the `-70.0` LUFS floor, or `-inf`) or the output is
    /// unparsable, so below-gate noise is never treated as a measured level.
    static func parseIntegratedLoudness(_ stderr: String) -> Double? {
        guard let summary = stderr.range(of: "Summary:", options: .backwards) else { return nil }
        for line in stderr[summary.upperBound...].split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("I:"), trimmed.hasSuffix("LUFS") else { continue }
            let value = trimmed.dropFirst(2).dropLast(4).trimmingCharacters(in: .whitespaces)
            guard let lufs = Double(value), lufs.isFinite, lufs > absoluteGateLUFS else { return nil }
            return lufs
        }
        return nil
    }

    /// FFmpeg writes a long startup banner ("ffmpeg version X... configuration:
    /// --prefix=... --enable-...") before the actual error message. The
    /// telemetry path truncates `error_detail` to ~512 chars from the front,
    /// so the banner used to crowd out the real failure reason. Keep the tail
    /// instead — `dyld` / "Library not loaded" / "No such file" / etc. are all
    /// emitted at the end of stderr, so this preserves diagnostics for the
    /// fallback-path check at the call site too.
    static func tailForError(_ stderr: String, limit: Int = 480) -> String {
        guard limit > 0 else { return "Unknown error" }

        let whitespace = CharacterSet.whitespacesAndNewlines
        let isMeaningful: (Character) -> Bool = { character in
            !character.unicodeScalars.allSatisfy { whitespace.contains($0) }
        }

        guard let start = stderr.firstIndex(where: isMeaningful),
              let end = stderr.lastIndex(where: isMeaningful)
        else {
            return "Unknown error"
        }

        let trimmed = stderr[start...end]
        guard let suffixStart = trimmed.index(
            trimmed.endIndex,
            offsetBy: -limit,
            limitedBy: trimmed.startIndex
        ), suffixStart != trimmed.startIndex else {
            return String(trimmed)
        }

        return "...\(trimmed[suffixStart...])"
    }

    private func ensureTempDir() throws -> URL {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("macparakeet", isDirectory: true)
        if !FileManager.default.fileExists(atPath: tempDir.path) {
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        }
        return tempDir
    }

    private func findFFmpeg() throws -> String {
        do {
            return try BinaryBootstrap.requireRuntimeFFmpegPath()
        } catch {
            throw AudioProcessorError.conversionFailed(
                "FFmpeg is unavailable for this runtime. Reinstall MacParakeet, or for `swift run` set `MACPARAKEET_FFMPEG_PATH` or ensure `ffmpeg` is in PATH."
            )
        }
    }

    private func runProcessAndWait(_ process: Process, timeout: TimeInterval) async throws {
        try process.run()
        try await ChildProcessWaiter.waitUntilExit(
            process,
            timeout: timeout,
            timeoutError: AudioProcessorError.conversionFailed("FFmpeg conversion timed out")
        )
    }
}
