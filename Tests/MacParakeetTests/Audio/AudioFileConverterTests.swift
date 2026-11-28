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
            "[0:a]volume=18.0dB,alimiter=limit=0.95:level=disabled,pan=stereo|c0=c0|c1=0*c0,adelay=0|0[a0];[1:a]pan=stereo|c0=0*c0|c1=c0,adelay=0|0[a1];[a0][a1]amix=inputs=2:duration=longest:normalize=0[a]"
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
        XCTAssertNil(AudioFileConverter.parseIntegratedLoudness("no summary here"))
        XCTAssertNil(AudioFileConverter.parseIntegratedLoudness("Summary:\n  Loudness range:\n    LRA: 4 LU\n"))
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
