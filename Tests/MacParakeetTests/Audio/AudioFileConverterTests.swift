import XCTest
@testable import MacParakeetCore

final class AudioFileConverterTests: XCTestCase {

    func testSingleInputMeetingNormalizationSelectsFirstAudioAndDisablesVideo() {
        let args = AudioFileConverter().ffmpegMixArguments(
            inputPaths: ["/tmp/meeting.mov"], outputPath: "/tmp/system-raw.m4a")
        XCTAssertTrue(args.contains("-vn"))
        XCTAssertTrue(zip(args, args.dropFirst()).contains { $0 == "-map" && $1 == "0:a:0" })
    }

    func testSupportedAudioExtensions() {
        XCTAssertTrue(AudioFileConverter.isSupported(extension: "mp3"))
        XCTAssertTrue(AudioFileConverter.isSupported(extension: "wav"))
        XCTAssertTrue(AudioFileConverter.isSupported(extension: "m4a"))
        XCTAssertTrue(AudioFileConverter.isSupported(extension: "flac"))
        XCTAssertTrue(AudioFileConverter.isSupported(extension: "ogg"))
        XCTAssertTrue(AudioFileConverter.isSupported(extension: "opus"))
    }

    func testSupportedVideoExtensions() {
        XCTAssertTrue(AudioFileConverter.isSupported(extension: "mp4"))
        XCTAssertTrue(AudioFileConverter.isSupported(extension: "mov"))
        XCTAssertTrue(AudioFileConverter.isSupported(extension: "mkv"))
        XCTAssertTrue(AudioFileConverter.isSupported(extension: "webm"))
        XCTAssertTrue(AudioFileConverter.isSupported(extension: "avi"))
    }

    func testUnsupportedExtensions() {
        XCTAssertFalse(AudioFileConverter.isSupported(extension: "txt"))
        XCTAssertFalse(AudioFileConverter.isSupported(extension: "pdf"))
        XCTAssertFalse(AudioFileConverter.isSupported(extension: "doc"))
        XCTAssertFalse(AudioFileConverter.isSupported(extension: "jpg"))
    }

    func testCaseInsensitiveExtension() {
        XCTAssertTrue(AudioFileConverter.isSupported(extension: "MP3"))
        XCTAssertTrue(AudioFileConverter.isSupported(extension: "WAV"))
        XCTAssertTrue(AudioFileConverter.isSupported(extension: "Mp4"))
    }

    func testFFmpegArguments() {
        let converter = AudioFileConverter()
        let args = converter.ffmpegArguments(inputPath: "/tmp/input.mp3", outputPath: "/tmp/output.wav")

        XCTAssertTrue(args.contains("-i"))
        XCTAssertTrue(args.contains("/tmp/input.mp3"))
        XCTAssertTrue(args.contains("-ar"))
        XCTAssertTrue(args.contains("16000"))
        XCTAssertTrue(args.contains("-ac"))
        XCTAssertTrue(args.contains("1"))
        XCTAssertTrue(args.contains("-f"))
        XCTAssertTrue(args.contains("wav"))
        XCTAssertTrue(args.contains("-acodec"))
        XCTAssertTrue(args.contains("pcm_f32le"))
        XCTAssertTrue(args.contains("-y"))
        XCTAssertTrue(args.contains("/tmp/output.wav"))
        XCTAssertFalse(args.contains("-map"))
    }

    func testFFmpegArgumentsMapExplicitAudioTrackOrdinal() {
        let converter = AudioFileConverter()

        let args = converter.ffmpegArguments(
            inputPath: "/tmp/input.mkv",
            outputPath: "/tmp/output.wav",
            audioTrackOrdinal: 1
        )

        guard let mapIndex = args.firstIndex(of: "-map") else {
            return XCTFail("Missing explicit audio-track map")
        }
        XCTAssertEqual(args[mapIndex + 1], "0:a:1")
        XCTAssertLessThan(mapIndex, try XCTUnwrap(args.firstIndex(of: "-ar")))
    }

    func testFFmpegMixArgumentsPreserveStereoForMicAndSystem() {
        let converter = AudioFileConverter()
        let args = converter.ffmpegMixArguments(
            inputPaths: ["/tmp/mic.m4a", "/tmp/system-raw.m4a"],
            outputPath: "/tmp/meeting-playback.m4a"
        )

        XCTAssertTrue(args.contains("-filter_complex"))
        XCTAssertTrue(args.contains(
            "[0:a]pan=stereo|c0=c0|c1=0*c0,adelay=0|0[a0];[1:a]pan=stereo|c0=0*c0|c1=c0,adelay=0|0[a1];[a0][a1]amix=inputs=2:duration=longest:normalize=0[a]"
        ))
        XCTAssertTrue(args.contains("-map"))
        XCTAssertTrue(args.contains("[a]"))
        XCTAssertTrue(args.contains("-ac"))
        XCTAssertTrue(args.contains("2"))
    }

    func testFFmpegMixArgumentsApplySourceAlignmentDelays() {
        let converter = AudioFileConverter()
        let alignment = MeetingSourceAlignment(
            meetingOriginHostTime: nil,
            microphone: .init(
                firstHostTime: nil,
                lastHostTime: nil,
                startOffsetMs: 0,
                writtenFrameCount: 48_000,
                sampleRate: 48_000
            ),
            system: .init(
                firstHostTime: nil,
                lastHostTime: nil,
                startOffsetMs: 150,
                writtenFrameCount: 48_000,
                sampleRate: 48_000
            )
        )

        let args = converter.ffmpegMixArguments(
            inputPaths: ["/tmp/mic.m4a", "/tmp/system-raw.m4a"],
            outputPath: "/tmp/meeting-playback.m4a",
            sourceAlignment: alignment
        )

        XCTAssertTrue(args.contains("-filter_complex"))
        XCTAssertTrue(args.contains(
            "[0:a]pan=stereo|c0=c0|c1=0*c0,adelay=0|0[a0];[1:a]pan=stereo|c0=0*c0|c1=c0,adelay=150|150[a1];[a0][a1]amix=inputs=2:duration=longest:normalize=0[a]"
        ))
    }

    func testPlaybackGainsBoostOnlyTheQuieterSource() {
        let quietMic = AudioFileConverter.PlaybackGains.matching(
            microphoneLUFS: -40, systemLUFS: -28)
        XCTAssertEqual(quietMic, .init(microphoneDb: 12, systemDb: 0))

        let quietSystem = AudioFileConverter.PlaybackGains.matching(
            microphoneLUFS: -20, systemLUFS: -30)
        XCTAssertEqual(quietSystem, .init(microphoneDb: 0, systemDb: 10))
    }

    func testPlaybackGainsCapTheBoostAndSkipSmallGaps() {
        XCTAssertEqual(
            AudioFileConverter.PlaybackGains.matching(microphoneLUFS: -63, systemLUFS: -34),
            .init(microphoneDb: AudioFileConverter.PlaybackGains.maxBoostDb, systemDb: 0))
        XCTAssertEqual(
            AudioFileConverter.PlaybackGains.matching(microphoneLUFS: -22, systemLUFS: -20),
            .unity)
    }

    func testPlaybackGainsStayUnityWithoutAUsableMeasurement() {
        XCTAssertEqual(
            AudioFileConverter.PlaybackGains.matching(microphoneLUFS: nil, systemLUFS: -20), .unity)
        XCTAssertEqual(
            AudioFileConverter.PlaybackGains.matching(microphoneLUFS: -40, systemLUFS: nil), .unity)
        XCTAssertEqual(
            AudioFileConverter.PlaybackGains.matching(
                microphoneLUFS: -.infinity, systemLUFS: -20), .unity)
    }

    func testDualSourceMixAppliesGainAndLimiterOnlyToBoostedSource() {
        let args = AudioFileConverter().ffmpegMixArguments(
            inputPaths: ["/tmp/mic.m4a", "/tmp/system-raw.m4a"],
            outputPath: "/tmp/meeting-playback.m4a",
            playbackGains: .init(microphoneDb: 18, systemDb: 0)
        )

        XCTAssertTrue(args.contains(
            "[0:a]volume=18.0dB,alimiter=limit=0.95:level=disabled:latency=1,pan=stereo|c0=c0|c1=0*c0,adelay=0|0[a0];[1:a]pan=stereo|c0=0*c0|c1=c0,adelay=0|0[a1];[a0][a1]amix=inputs=2:duration=longest:normalize=0[a]"
        ))
    }

    func testIntegratedLoudnessIsParsedFromTheEbur128Summary() {
        let stderr = """
            Input #0, mov,mp4,m4a,3gp,3g2,mj2, from 'mic.m4a':
            Summary:

              Integrated loudness:
                I:         -62.7 LUFS
                Threshold: -72.7 LUFS

              Loudness range:
                LRA:         4.8 LU
            """
        XCTAssertEqual(try XCTUnwrap(AudioFileConverter.parseIntegratedLoudness(stderr)), -62.7, accuracy: 0.001)
    }

    func testIntegratedLoudnessIsNilForSilenceOrUnparsableOutput() {
        XCTAssertNil(AudioFileConverter.parseIntegratedLoudness("Summary:\n\n    I:         -inf LUFS\n"))
        // No block above the absolute gate: ebur128 reports the -70.0 floor, not -inf.
        XCTAssertNil(AudioFileConverter.parseIntegratedLoudness("Summary:\n\n    I:         -70.0 LUFS\n"))
        XCTAssertNil(AudioFileConverter.parseIntegratedLoudness("no summary here"))
        XCTAssertNil(AudioFileConverter.parseIntegratedLoudness("Summary:\n  Loudness range:\n    LRA: 4 LU\n"))
    }

    /// Runs the real FFmpeg: the limiter's lookahead must not shift the boosted
    /// channel against the unboosted one.
    func testBoostedChannelKeepsItsTimingAgainstTheUnboostedMix() throws {
        guard let ffmpeg = try? BinaryBootstrap.requireRuntimeFFmpegPath() else {
            throw XCTSkip("FFmpeg is not installed")
        }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("playback-timing-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let micURL = dir.appendingPathComponent("mic.wav")
        let systemURL = dir.appendingPathComponent("system.wav")
        try Self.wavData(impulseAtSecond: 1.0, amplitude: 0.05).write(to: micURL)
        try Self.wavData(impulseAtSecond: 2.0, amplitude: 0.05).write(to: systemURL)

        func micOnsetMs(gains: AudioFileConverter.PlaybackGains) throws -> Double {
            let out = dir.appendingPathComponent("mix-\(gains.microphoneDb).m4a")
            let args = AudioFileConverter().ffmpegMixArguments(
                inputPaths: [micURL.path, systemURL.path],
                outputPath: out.path,
                playbackGains: gains)
            try Self.run(ffmpeg, args)
            let pcm = try Self.run(
                ffmpeg,
                ["-nostdin", "-loglevel", "error", "-i", out.path, "-f", "f32le", "-ac", "2", "-"])
            let samples = pcm.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            let micChannel = stride(from: 0, to: samples.count, by: 2).map { samples[$0] }
            let index = try XCTUnwrap(micChannel.firstIndex { abs($0) > 0.02 })
            return Double(index) / 48.0
        }

        let unity = try micOnsetMs(gains: .unity)
        let boosted = try micOnsetMs(gains: .init(microphoneDb: 18, systemDb: 0))
        XCTAssertEqual(boosted, unity, accuracy: 1.0)
    }

    private static func wavData(impulseAtSecond: Double, amplitude: Double) -> Data {
        let rate = 16_000
        let count = rate * 4
        var samples = [Int16](repeating: 0, count: count)
        let start = Int(impulseAtSecond * Double(rate))
        for i in start..<(start + 160) { samples[i] = Int16(amplitude * 32_767) }
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: Array("RIFF".utf8)); append(UInt32(36 + count * 2))
        data.append(contentsOf: Array("WAVEfmt ".utf8)); append(UInt32(16))
        append(UInt16(1)); append(UInt16(1)); append(UInt32(rate)); append(UInt32(rate * 2))
        append(UInt16(2)); append(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); append(UInt32(count * 2))
        for sample in samples { append(sample) }
        return data
    }

    @discardableResult
    private static func run(_ executable: String, _ arguments: [String]) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let stdout = Pipe()
        // A file, not a pipe: reading stdout to the end must not deadlock on a full stderr buffer.
        let stderrURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ffmpeg-test-stderr-\(UUID().uuidString).log")
        FileManager.default.createFile(atPath: stderrURL.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: stderrURL) }
        let stderrHandle = try FileHandle(forWritingTo: stderrURL)
        defer { try? stderrHandle.close() }
        process.standardOutput = stdout
        process.standardError = stderrHandle
        try process.run()
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let stderr = (try? String(contentsOf: stderrURL, encoding: .utf8)) ?? ""
        XCTAssertEqual(
            process.terminationStatus, 0,
            "ffmpeg \(arguments.joined(separator: " ")) failed: \(stderr)")
        return data
    }

    func testFFmpegMixArgumentsKeepLongestDualSourceDuration() {
        let converter = AudioFileConverter()
        let args = converter.ffmpegMixArguments(
            inputPaths: ["/tmp/mic.m4a", "/tmp/system-raw.m4a"],
            outputPath: "/tmp/meeting-playback.m4a"
        )

        guard let filterFlagIndex = args.firstIndex(of: "-filter_complex") else {
            return XCTFail("Missing -filter_complex in ffmpeg mix args")
        }
        guard args.indices.contains(filterFlagIndex + 1) else {
            return XCTFail("Missing -filter_complex value")
        }

        let filterArg = args[filterFlagIndex + 1]
        XCTAssertTrue(filterArg.contains("duration=longest"))
        XCTAssertTrue(filterArg.contains("normalize=0"))
    }

    func testTailForErrorKeepsFailureReasonFromEnd() {
        let stderr = """
        ffmpeg version 8.1 Copyright ...
          configuration: --prefix=/opt/homebrew --enable-libx264 --enable-libx265
        Input #0, mov,mp4,m4a,3gp,3g2,mj2, from '/tmp/input.mp4':
        Error opening input file /tmp/input.mp4.
        Error opening input files: No such file or directory
        """

        let tail = AudioFileConverter.tailForError(stderr, limit: 90)

        XCTAssertTrue(tail.hasPrefix("..."))
        XCTAssertTrue(tail.contains("Error opening input files"))
        XCTAssertTrue(tail.contains("No such file or directory"))
        XCTAssertFalse(tail.contains("ffmpeg version"))
    }

    func testTailForErrorTrimsWithoutLosingErrorBeforeTrailingWhitespace() {
        let stderr = "ffmpeg banner\nactual failure reason" + String(repeating: "\n ", count: 100)

        let tail = AudioFileConverter.tailForError(stderr, limit: 64)

        XCTAssertEqual(tail, "ffmpeg banner\nactual failure reason")
    }

    func testTailForErrorEmptyInputUsesUnknownError() {
        XCTAssertEqual(AudioFileConverter.tailForError(" \n\t "), "Unknown error")
        XCTAssertEqual(AudioFileConverter.tailForError("actual error", limit: 0), "Unknown error")
    }

    func testConvertUnsupportedFormat() async {
        let converter = AudioFileConverter()
        let url = URL(fileURLWithPath: "/tmp/test.txt")

        do {
            _ = try await converter.convert(fileURL: url)
            XCTFail("Should have thrown for unsupported format")
        } catch let error as AudioProcessorError {
            if case .unsupportedFormat(let ext) = error {
                XCTAssertEqual(ext, "txt")
            } else {
                XCTFail("Wrong error type: \(error)")
            }
        } catch {
            XCTFail("Wrong error type: \(error)")
        }
    }

}
